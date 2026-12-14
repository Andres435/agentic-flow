#Requires -Version 7

# Merge several .trx files into one: results, definitions and entries appended, counters summed,
# and a non-Completed outcome from any file wins.
function Merge-TrxFile {
    param(
        [Parameter(Mandatory)][string[]]$Files,
        [Parameter(Mandatory)][string]$Destination
    )
    $writerSettings = [System.Xml.XmlWriterSettings]::new()
    $writerSettings.Encoding = [Text.UTF8Encoding]::new($false)
    $writerSettings.Indent = $true
    $base = [System.Xml.XmlDocument]::new()
    $base.Load($Files[0])
    $ns = [System.Xml.XmlNamespaceManager]::new($base.NameTable)
    $ns.AddNamespace('t', $base.DocumentElement.NamespaceURI)
    $counters = $base.SelectSingleNode('//t:ResultSummary/t:Counters', $ns)
    $summary = $base.SelectSingleNode('//t:ResultSummary', $ns)
    foreach ($file in @($Files | Select-Object -Skip 1)) {
        $doc = [System.Xml.XmlDocument]::new()
        $doc.Load($file)
        $dns = [System.Xml.XmlNamespaceManager]::new($doc.NameTable)
        $dns.AddNamespace('t', $doc.DocumentElement.NamespaceURI)
        foreach ($section in 'Results', 'TestDefinitions', 'TestEntries') {
            $from = $doc.SelectSingleNode("/t:TestRun/t:$section", $dns)
            if (-not $from) { continue }
            $to = $base.SelectSingleNode("/t:TestRun/t:$section", $ns)
            if (-not $to) { $to = $base.DocumentElement.AppendChild($base.CreateElement($section, $base.DocumentElement.NamespaceURI)) }
            foreach ($child in @($from.ChildNodes)) { [void]$to.AppendChild($base.ImportNode($child, $true)) }
        }
        $other = $doc.SelectSingleNode('//t:ResultSummary/t:Counters', $dns)
        if ($counters -and $other) {
            foreach ($attr in @($other.Attributes)) {
                $mine = [int]0
                [void][int]::TryParse($counters.GetAttribute($attr.Name), [ref]$mine)
                $theirs = [int]0
                if ([int]::TryParse($attr.Value, [ref]$theirs)) { $counters.SetAttribute($attr.Name, [string]($mine + $theirs)) }
            }
        }
        $otherSummary = $doc.SelectSingleNode('//t:ResultSummary', $dns)
        if ($summary -and $otherSummary -and $otherSummary.GetAttribute('outcome') -ne 'Completed') {
            $summary.SetAttribute('outcome', $otherSummary.GetAttribute('outcome'))
        }
    }
    $writer = [System.Xml.XmlWriter]::Create($Destination, $writerSettings)
    try { $base.Save($writer) } finally { $writer.Dispose() }
}
