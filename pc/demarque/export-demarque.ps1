# GES - export automatique de la demarque Videor (LECTURE SEULE de la base SQL Server de Videor)
# Lit les releves "Casses et Demarques" (table DOCUMENTS, TYPDOC = 'Q') et leurs produits (LIGNES_DOCUMENT),
# puis ecrit :
#  - Documents\CLAUDE CODE\DEMARQUE\demarque.csv (meme format que l'export Videor, pour controle)
#  - demarque-videor.json dans le dossier des donnees de GESMAR (lu automatiquement par GESMAR)
# A chaque passage (toutes les heures), actualise aussi les fichiers articles de Videor (prix de vente, prix d'achat,
# colisage, codes-barres, rayons, fournisseurs, stock) dans Documents\CLAUDE CODE\ARTICLES.
# Aucune ecriture dans la base : seulement des SELECT, sans verrou (READ UNCOMMITTED), connexion en lecture seule.
param([int]$Jours = 62, [string]$Depuis = '', [switch]$Articles)
$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
$dossier = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'CLAUDE CODE\DEMARQUE'  # hors des dossiers de Videor
New-Item -ItemType Directory -Force -Path $dossier | Out-Null
$log = Join-Path $dossier 'export-demarque.log'
function Log($m) { $l = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $m; Add-Content -Path $log -Value $l -Encoding UTF8; Write-Host $l }
try { if ((Get-Item $log -ErrorAction SilentlyContinue).Length -gt 200KB) { Remove-Item $log -Force } } catch {}

function Lire($cs, $sql, $delai = 600) {
  $cn = New-Object System.Data.SqlClient.SqlConnection $cs
  $cn.Open()
  try {
    $cmd = $cn.CreateCommand(); $cmd.CommandTimeout = $delai  # 30/11 : 120 s ne suffisait pas a BREDIS (grosse table LIGNES_DOCUMENT)
    $cmd.CommandText = 'SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; ' + $sql
    $t = New-Object System.Data.DataTable
    $t.Load($cmd.ExecuteReader())
    return ,$t
  } finally { $cn.Close() }
}

$echec = 0; $cs = $null
try {
  # 1) serveur et base de Videor (instance VIDEOR, base G20_...)
  $srv = '.\VIDEOR'
  if (-not (Get-Service -Name 'MSSQL$VIDEOR' -ErrorAction SilentlyContinue)) { throw 'Service SQL Server (VIDEOR) introuvable sur ce PC' }
  $csM = "Server=$srv;Database=master;Integrated Security=SSPI;Connect Timeout=15;Application Name=GES-demarque;ApplicationIntent=ReadOnly"
  $b = Lire $csM "SELECT name FROM sys.databases WHERE name LIKE 'G20%' ORDER BY name"
  if ($b.Rows.Count -lt 1) { throw 'Base G20_... introuvable' }
  $db = [string]$b.Rows[0].name
  $mag = if ($db -match 'CLAMART') { 'clamart' } elseif ($db -match 'LONGJUMEAU|BREDIS') { 'bredis' } else { '' }
  $raisoc = $db -replace '_', ' '
  $cs = "Server=$srv;Database=$db;Integrated Security=SSPI;Connect Timeout=15;Application Name=GES-demarque;ApplicationIntent=ReadOnly"

  # 2) colonnes disponibles (la structure peut changer avec une mise a jour de Videor)
  $C = Lire $cs "SELECT TABLE_NAME, COLUMN_NAME FROM INFORMATION_SCHEMA.COLUMNS WHERE TABLE_NAME IN ('LIGNES_DOCUMENT','ARTICLE','DOCUMENTS')"
  $col = @{}; foreach ($r in $C.Rows) { $col[([string]$r.TABLE_NAME + '.' + [string]$r.COLUMN_NAME).ToUpper()] = 1 }
  function A($t, $n) { return $col.ContainsKey(($t + '.' + $n).ToUpper()) }
  function Pr($t, $noms) { foreach ($n in $noms) { if (A $t $n) { return $n } }; return $null }
  $lien = A 'LIGNES_DOCUMENT' 'ID_DOCUM'
  $joinArt = (A 'LIGNES_DOCUMENT' 'ID_ART') -and (A 'ARTICLE' 'ID_ART')
  $codes = @('COD_ART', 'CODE_ART', 'CODART', 'CODE', 'CODE_ARTICLE')
  $eans = @('EAN', 'GENCOD', 'CODE_EAN', 'EAN13')
  $x = Pr 'LIGNES_DOCUMENT' $codes; $cCode = if ($x) { "l.[$x]" } elseif ($joinArt -and ($y = Pr 'ARTICLE' $codes)) { "a.[$y]" } else { "''" }
  $x = Pr 'LIGNES_DOCUMENT' $eans; $cEan = if ($x) { "l.[$x]" } elseif ($joinArt -and ($y = Pr 'ARTICLE' $eans)) { "a.[$y]" } else { "''" }
  $x = Pr 'LIGNES_DOCUMENT' @('PX_UNIT_HT', 'PU_HT', 'PXUNIT_HT', 'PX_HT'); $cPuHt = if ($x) { "l.[$x]" } else { 'NULL' }
  $x = Pr 'LIGNES_DOCUMENT' @('PX_UNIT_TTC', 'PU_TTC', 'PXUNIT_TTC', 'PX_TTC'); $cPuTtc = if ($x) { "l.[$x]" } else { 'NULL' }

  if ($Depuis -match '^\d{4}-\d{2}-\d{2}$') { $dep = $Depuis } else { $dep = (Get-Date).AddDays(-$Jours).ToString('yyyy-MM-dd') }
  $depSql = $dep -replace '-', ''  # AAAAMMJJ : sans ambiguite quelle que soit la langue de SQL Server
  if ($lien) {
    # 30/11 : d'abord les releves (petite table), puis leurs lignes par la liste de leurs ID_DOCUM (plus rapide sur une grosse base)
    $D = Lire $cs "SELECT d.ID_DOCUM FROM DOCUMENTS d WHERE d.TYPDOC = 'Q' AND d.DATE_DOC >= '$depSql'"
    $idsD = @($D.Rows | ForEach-Object { "'" + ([string]$_.ID_DOCUM).Replace("'", "''") + "'" })
    if (-not $idsD) { $idsD = @("'-1'") }
    $sql = "SELECT d.TYPTIERS, d.TYPDOC, d.NODOC, d.DATE_DOC, d.TOT_HT, d.TOT_TTC, l.TYPLIG, $cCode AS CODE, $cEan AS EAN, l.DESIG_LIG, l.QTE_CDE, $cPuHt AS PX_UNIT_HT, $cPuTtc AS PX_UNIT_TTC, l.TOT_HT AS TOT_HT_LIGNE, l.TOT_TTC AS TOT_TTC_LIGNE, l.NOLIG " +
           "FROM DOCUMENTS d LEFT JOIN LIGNES_DOCUMENT l ON l.ID_DOCUM = d.ID_DOCUM " + $(if ($joinArt) { 'LEFT JOIN ARTICLE a ON a.ID_ART = l.ID_ART ' } else { '' }) +
           "WHERE d.ID_DOCUM IN (" + ($idsD -join ',') + ") ORDER BY d.NODOC, l.NOLIG"
  } else {
    Log 'Attention : lien releve -> produits introuvable (ID_DOCUM) : export des releves sans le detail des produits'
    $sql = "SELECT d.TYPTIERS, d.TYPDOC, d.NODOC, d.DATE_DOC, d.TOT_HT, d.TOT_TTC, '' AS TYPLIG, '' AS CODE, '' AS EAN, '' AS DESIG_LIG, NULL AS QTE_CDE, NULL AS PX_UNIT_HT, NULL AS PX_UNIT_TTC, NULL AS TOT_HT_LIGNE, NULL AS TOT_TTC_LIGNE, NULL AS NOLIG FROM DOCUMENTS d WHERE d.TYPDOC = 'Q' AND d.DATE_DOC >= '$depSql' ORDER BY d.NODOC"
  }
  $T = Lire $cs $sql

  # 3) CSV au format de l'export Videor « Casses et Demarques »
  function V($v) { if ($v -eq $null -or $v -is [DBNull]) { return '' }; if ($v -is [datetime]) { return $v.ToString('dd/MM/yyyy') }; if ($v -is [decimal] -or $v -is [double]) { return ([decimal]$v).ToString($inv) }; return (([string]$v) -replace '[;\r\n]', ' ').Trim() }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('CODTIERS;RAISOC;TYPTIERS;TYPDOC;NODOC;DATE_DOC;TOT_HT;TOT_TTC;TYPLIG;CODE;EAN;DESIG_LIG;QTE_CDE;PX_UNIT_HT;PX_UNIT_TTC;CODE_TVA;TOT_HT_LIGNE;TOT_TTC_LIGNE;PV_TTC;NBR_COLIS;NOLIG')
  $rel = @{}
  foreach ($r in $T.Rows) {
    $rel[[string]$r.NODOC] = 1
    $f = @('', $raisoc, (V $r.TYPTIERS), (V $r.TYPDOC), (V $r.NODOC), (V $r.DATE_DOC), (V $r.TOT_HT), (V $r.TOT_TTC), (V $r.TYPLIG), (V $r.CODE), (V $r.EAN), (V $r.DESIG_LIG), (V $r.QTE_CDE), (V $r.PX_UNIT_HT), (V $r.PX_UNIT_TTC), '', (V $r.TOT_HT_LIGNE), (V $r.TOT_TTC_LIGNE), '', '', (V $r.NOLIG))
    [void]$sb.AppendLine($f -join ';')
  }
  $csv = $sb.ToString()
  $utf8 = New-Object System.Text.UTF8Encoding($false)
  [IO.File]::WriteAllText((Join-Path $dossier 'demarque.csv'), $csv, (New-Object System.Text.UTF8Encoding($true)))

  # 4) fichier lu par GESMAR (dossier des donnees : GES\GESMAR\donnees, sinon ancien GESMAR\donnees)
  $o = [ordered]@{ v = 1; quand = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); base = $db; mag = $mag; depuis = $dep; nb = $rel.Count; lignes = $T.Rows.Count; csv = $csv }
  $json = $o | ConvertTo-Json -Compress
  $cibles = @((Join-Path $env:APPDATA 'GES\GESMAR\donnees'), (Join-Path $env:APPDATA 'GESMAR\donnees')) | Where-Object { Test-Path $_ }
  if (-not $cibles) { throw 'Dossier des donnees de GESMAR introuvable (GES installe ?)' }
  foreach ($d in $cibles) { $f = Join-Path $d 'demarque-videor.json'; [IO.File]::WriteAllText($f + '.tmp', $json, $utf8); Move-Item -Force ($f + '.tmp') $f }
  Log ("OK : base $db, " + $rel.Count + ' releves, ' + $T.Rows.Count + " lignes depuis le $dep -> " + ($cibles -join ', '))
} catch {
  Log ('ERREUR : ' + $_.Exception.Message)
  $echec = 1
}

# 5) fichiers articles : a chaque passage horaire (si la derniere mise a jour a plus de 45 min), ou tout de suite avec -Articles ;
#    liste des fruits et legumes (fournisseur n° 2) : a chaque passage
try {
  $dosArt = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'CLAUDE CODE\ARTICLES'
  New-Item -ItemType Directory -Force -Path $dosArt | Out-Null
  $repere = Join-Path $dosArt 'articles-derniere-mise-a-jour.txt'
  $vieux = -not (Test-Path $repere) -or ((Get-Date) - (Get-Item $repere).LastWriteTime).TotalMinutes -ge 45
  if ($cs) {
    $t0 = Get-Date
    $fr = [Globalization.CultureInfo]::GetCultureInfo('fr-FR')
    $bom = New-Object System.Text.UTF8Encoding($true)
    # ecrit le resultat d'une requete dans un CSV (« ; », virgule decimale, ouvrable dans Excel), ligne par ligne
    function Ecrire($sql, $fichier) {
      $cn = New-Object System.Data.SqlClient.SqlConnection $cs; $cn.Open()
      $tmp = $fichier + '.tmp'
      $w = New-Object IO.StreamWriter($tmp, $false, $bom)
      try {
        $cmd = $cn.CreateCommand(); $cmd.CommandTimeout = 300
        $cmd.CommandText = 'SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; ' + $sql
        $rd = $cmd.ExecuteReader(); $n = 0
        $w.WriteLine(((0..($rd.FieldCount - 1)) | ForEach-Object { $rd.GetName($_) }) -join ';')
        $nc = $rd.FieldCount; $vals = New-Object object[] $nc; $parts = New-Object string[] $nc
        while ($rd.Read()) {
          [void]$rd.GetValues($vals)
          for ($i = 0; $i -lt $nc; $i++) {
            $v = $vals[$i]
            if ($v -is [DBNull]) { $parts[$i] = '' }
            elseif ($v -is [string]) { $parts[$i] = $v.Replace(';', ' ').Replace("`r", ' ').Replace("`n", ' ').Trim() }
            elseif ($v -is [datetime]) { $parts[$i] = $v.ToString('dd/MM/yyyy') }
            elseif ($v -is [decimal] -or $v -is [double] -or $v -is [single]) { $parts[$i] = ([decimal]$v).ToString($fr) }
            else { $parts[$i] = [string]$v }
          }
          $w.WriteLine([string]::Join(';', $parts)); $n++
        }
        $rd.Close()
      } finally { $w.Close(); $cn.Close() }
      Move-Item -Force $tmp $fichier
      return $n
    }
    $toutesCols = Lire $cs "SELECT TABLE_NAME, COLUMN_NAME, DATA_TYPE FROM INFORMATION_SCHEMA.COLUMNS"
    $ca = @{}; $tab = @{}; $typ = @{}
    foreach ($r in $toutesCols.Rows) { $kc = ([string]$r.TABLE_NAME + '.' + [string]$r.COLUMN_NAME).ToUpper(); $ca[$kc] = 1; $typ[$kc] = ([string]$r.DATA_TYPE).ToLower(); $tab[([string]$r.TABLE_NAME).ToUpper()] = 1 }
    # (ne pas appeler cette fonction « AC » : AC est un alias de Add-Content dans PowerShell)
    function ColOk($t, $n) { return $ca.ContainsKey(($t + '.' + $n).ToUpper()) }
    function PC($t, $noms) { foreach ($n in $noms) { if (ColOk $t $n) { return $n } }; return $null }
    $magU = if ($mag) { $mag.ToUpper() } else { 'VIDEOR' }
    $bilan = @()
    $nk = PC 'NOMENCLATURE' @('ID_NOMEN'); $nl = PC 'NOMENCLATURE' @('LIBNOMEN', 'LIB_NOMEN', 'LIBELLE', 'LIBEL', 'DESIGNATION', 'DESCRIP1', 'NOM')
    $oR = if (ColOk 'REFERENCEMENT' 'ID_TIERS_MAG') { 'ORDER BY CASE WHEN x.ID_TIERS_MAG = 2 THEN 0 ELSE 1 END' } else { '' }  # 2 = le magasin
    function K($al, $t, $n, $nom) { if (ColOk $t $n) { return "$al.[$n] AS [$nom]" } else { return "NULL AS [$nom]" } }

    if ($Articles -or $vieux) {
    # a) une copie complete de chaque table utile (TIERS : code et nom seulement, sans adresses)
    $tables = @('ARTICLE', 'ARTICLE_COMPLEMENT', 'NOMENCLATURE', 'CODE_VENTE', 'REFERENCEMENT', 'REFERFOU', 'TARIF_FOU', 'STOCK', 'DIAPAR_ASSORT', 'PROMOTION', 'PROMO_MAG')
    foreach ($tb in $tables) {
      if (-not $tab.ContainsKey($tb)) { continue }
      try { $n = Ecrire "SELECT TOP 500000 * FROM [$tb]" (Join-Path $dosArt "$tb.csv"); $bilan += "$tb $n" } catch { Log ("Articles : table $tb non lue (" + $_.Exception.Message + ')') }
    }
    if ($tab.ContainsKey('TIERS')) {
      $ct = @('ID_TIERS', 'CODTIERS', 'TYPTIERS', 'RAISOC', 'NOM') | Where-Object { ColOk 'TIERS' $_ }
      if ($ct) { try { $n = Ecrire ('SELECT ' + (($ct | ForEach-Object { "[$_]" }) -join ', ') + ' FROM TIERS') (Join-Path $dosArt 'TIERS.csv'); $bilan += "TIERS $n" } catch { Log ('Articles : TIERS non lu (' + $_.Exception.Message + ')') } }
    }

    # b) fichier complet : une ligne par article (colonnes absentes de cette version de Videor = vides)
    $sel = @((K 'a' 'ARTICLE' 'COD_ART' 'CODE'), (K 'a' 'ARTICLE' 'DESCRIP1' 'LIBELLE'))
    $from = 'FROM ARTICLE a'
    if ((ColOk 'CODE_VENTE' 'ID_ART') -and (ColOk 'CODE_VENTE' 'EAN')) {
      $o = if (ColOk 'CODE_VENTE' 'ORDRE') { 'ORDER BY c.ORDRE' } else { '' }
      $w2 = if (ColOk 'CODE_VENTE' 'DATSUP') { 'AND c.DATSUP IS NULL' } else { '' }
      $sel += 'cv.EAN AS [EAN]'; $from += " OUTER APPLY (SELECT TOP 1 c.EAN FROM CODE_VENTE c WHERE c.ID_ART = a.ID_ART $w2 $o) cv"
    } else { $sel += 'NULL AS [EAN]' }
    # rayon : sous-famille -> famille -> rayon -> departement
    if ($nk -and $nl -and (ColOk 'NOMENCLATURE' 'ID_NIVSUP') -and (ColOk 'ARTICLE' 'ID_NOMEN')) {
      $from += ' LEFT JOIN NOMENCLATURE n1 ON n1.ID_NOMEN = a.ID_NOMEN LEFT JOIN NOMENCLATURE n2 ON n2.ID_NOMEN = n1.ID_NIVSUP LEFT JOIN NOMENCLATURE n3 ON n3.ID_NOMEN = n2.ID_NIVSUP LEFT JOIN NOMENCLATURE n4 ON n4.ID_NOMEN = n3.ID_NIVSUP'
      $sel += "n4.[$nl] AS [DEPARTEMENT]", "n3.[$nl] AS [RAYON]", "n2.[$nl] AS [FAMILLE]", "n1.[$nl] AS [SOUS_FAMILLE]"
    } else { $sel += 'NULL AS [DEPARTEMENT]', 'NULL AS [RAYON]', 'NULL AS [FAMILLE]', 'NULL AS [SOUS_FAMILLE]' }
    $sel += (K 'a' 'ARTICLE' 'TYPUNIT' 'UNITE'), (K 'a' 'ARTICLE' 'CODETVA' 'CODE_TVA')
    # prix magasin (REFERENCEMENT)
    $okR = ColOk 'REFERENCEMENT' 'ID_ART'
    if ($okR) { $from += " OUTER APPLY (SELECT TOP 1 * FROM REFERENCEMENT x WHERE x.ID_ART = a.ID_ART $oR) r" }
    foreach ($p in @(@('PVTTC', 'PV_TTC'), @('PVHT', 'PV_HT'), @('APVTTC', 'ANCIEN_PV_TTC'), @('PA_NET_MAG', 'PA_NET'), @('PA_BRUT_MAG', 'PA_BRUT'), @('DATE_TARIF', 'DATE_TARIF'), @('FLG_PROMO', 'PROMO'), @('DEFERENCE', 'DEREFERENCE'))) {
      if ($okR) { $sel += (K 'r' 'REFERENCEMENT' $p[0] $p[1]) } else { $sel += "NULL AS [$($p[1])]" }
    }
    if ($okR -and (ColOk 'REFERENCEMENT' 'PVHT') -and (ColOk 'REFERENCEMENT' 'PA_NET_MAG')) {
      $sel += 'CASE WHEN r.PVHT > 0 AND r.PA_NET_MAG > 0 THEN CAST(ROUND((r.PVHT - r.PA_NET_MAG) * 100.0 / r.PVHT, 1) AS decimal(9,1)) END AS [TAUX_MARGE_HT]'
    } else { $sel += 'NULL AS [TAUX_MARGE_HT]' }
    # fournisseur (celui du referencement, sinon le principal), reference et colisage
    if ((ColOk 'REFERFOU' 'ID_ART') -and (ColOk 'REFERFOU' 'ID_REFFOUR')) {
      $ord = @()
      if ($okR -and (ColOk 'REFERENCEMENT' 'ID_REFFOUR')) { $ord += 'CASE WHEN f.ID_REFFOUR = r.ID_REFFOUR THEN 0 ELSE 1 END' }
      if (ColOk 'REFERFOU' 'FLG_PRINCI') { $ord += 'f.FLG_PRINCI DESC' }
      $ob = if ($ord) { 'ORDER BY ' + ($ord -join ', ') } else { '' }
      $from += " OUTER APPLY (SELECT TOP 1 * FROM REFERFOU f WHERE f.ID_ART = a.ID_ART $ob) rf"
      $sel += (K 'rf' 'REFERFOU' 'REFFOUR' 'REF_FOURNISSEUR'), (K 'rf' 'REFERFOU' 'CONDI' 'COLISAGE')
      $tl = PC 'TIERS' @('RAISOC', 'NOM')
      if ((ColOk 'REFERFOU' 'ID_TIERS') -and (ColOk 'TIERS' 'ID_TIERS') -and $tl) {
        $from += ' LEFT JOIN TIERS t ON t.ID_TIERS = rf.ID_TIERS'
        $sel += (K 't' 'TIERS' 'CODTIERS' 'CODE_FOURNISSEUR'), "t.[$tl] AS [FOURNISSEUR]"
      } else { $sel += 'NULL AS [CODE_FOURNISSEUR]', 'NULL AS [FOURNISSEUR]' }
      if (ColOk 'TARIF_FOU' 'ID_REFFOUR') {
        $od = if (ColOk 'TARIF_FOU' 'DATE_PA') { 'ORDER BY y.DATE_PA DESC' } else { '' }
        $from += " OUTER APPLY (SELECT TOP 1 * FROM TARIF_FOU y WHERE y.ID_REFFOUR = rf.ID_REFFOUR $od) tf"
        $sel += (K 'tf' 'TARIF_FOU' 'PA_NET' 'PA_NET_FOURNISSEUR'), (K 'tf' 'TARIF_FOU' 'PA_BRUT' 'PA_BRUT_FOURNISSEUR'), (K 'tf' 'TARIF_FOU' 'PV' 'PV_CONSEILLE_TTC'), (K 'tf' 'TARIF_FOU' 'DATE_PA' 'DATE_PA')
      } else { $sel += 'NULL AS [PA_NET_FOURNISSEUR]', 'NULL AS [PA_BRUT_FOURNISSEUR]', 'NULL AS [PV_CONSEILLE_TTC]', 'NULL AS [DATE_PA]' }
    } else { $sel += 'NULL AS [REF_FOURNISSEUR]', 'NULL AS [COLISAGE]', 'NULL AS [CODE_FOURNISSEUR]', 'NULL AS [FOURNISSEUR]', 'NULL AS [PA_NET_FOURNISSEUR]', 'NULL AS [PA_BRUT_FOURNISSEUR]', 'NULL AS [PV_CONSEILLE_TTC]', 'NULL AS [DATE_PA]' }
    # stock
    if (ColOk 'STOCK' 'ID_ART') {
      $from += ' OUTER APPLY (SELECT TOP 1 * FROM STOCK z WHERE z.ID_ART = a.ID_ART) s'
      $sel += (K 's' 'STOCK' 'STK_DISP' 'STOCK'), (K 's' 'STOCK' 'PX_PMP' 'PMP'), (K 's' 'STOCK' 'DERN_PA' 'DERNIER_PA')
      # 30/11 (onglet Videor de GESTAT) : date du dernier achat et pertes cumulees
      $cdp = PC 'STOCK' @('DATE_DERN_PA', 'DAT_DERN_PA', 'DATDERN_PA', 'DATDERPA', 'DATE_DERNPA', 'DT_DERN_PA', 'DATDERNPA')
      $sel += $(if ($cdp) { "s.[$cdp] AS [DATE_DERNIER_PA]" } else { 'NULL AS [DATE_DERNIER_PA]' }), (K 's' 'STOCK' 'CUMUL_PERTE' 'PERTES')
    } else { $sel += 'NULL AS [STOCK]', 'NULL AS [PMP]', 'NULL AS [DERNIER_PA]', 'NULL AS [DATE_DERNIER_PA]', 'NULL AS [PERTES]' }
    # 30/11 (onglet Videor de GESTAT) : tous les codes-barres, poids, DLC, date de creation, nombre de fournisseurs
    if ((ColOk 'CODE_VENTE' 'ID_ART') -and (ColOk 'CODE_VENTE' 'EAN')) {
      $w4 = if (ColOk 'CODE_VENTE' 'DATSUP') { 'AND c4.DATSUP IS NULL' } else { '' }
      $sel += "STUFF((SELECT ' ' + LTRIM(RTRIM(CAST(c4.EAN AS varchar(50)))) FROM CODE_VENTE c4 WHERE c4.ID_ART = a.ID_ART $w4 FOR XML PATH('')), 1, 1, '') AS [TOUS_EAN]"
    } else { $sel += 'NULL AS [TOUS_EAN]' }
    $sel += (K 'a' 'ARTICLE' 'POIDS' 'POIDS')
    if ((ColOk 'ARTICLE_COMPLEMENT' 'ID_ART') -and (ColOk 'ARTICLE_COMPLEMENT' 'DLC_NBJ')) { $sel += '(SELECT TOP 1 ac.DLC_NBJ FROM ARTICLE_COMPLEMENT ac WHERE ac.ID_ART = a.ID_ART) AS [DLC_JOURS]' } else { $sel += 'NULL AS [DLC_JOURS]' }
    $cdc = PC 'ARTICLE' @('DATCRE', 'DATE_CRE', 'DAT_CRE', 'DATE_CREATION', 'DATCREA', 'DATCREAT', 'DT_CREATION', 'DATE_CREAT')
    $sel += $(if ($cdc) { "a.[$cdc] AS [DATE_CREATION]" } else { 'NULL AS [DATE_CREATION]' })
    if (ColOk 'REFERFOU' 'ID_ART') { $sel += '(SELECT COUNT(*) FROM REFERFOU f5 WHERE f5.ID_ART = a.ID_ART) AS [NB_FOURNISSEURS]' } else { $sel += 'NULL AS [NB_FOURNISSEURS]' }
    # 30/11 (onglet Videor de GESTAT) : promotion en cours ou a venir de chaque article (operations de 2 semaines, du lundi au dimanche)
    #   tables PROMO_MAG / PROMOTION : colonnes detectees (ID_ART, date de debut, date de fin, prix, libelle), seules ou reliees par un ID commun
    $promoLog = ''
    try {
      function ColsDe($t) { return @($ca.Keys | Where-Object { $_.StartsWith($t + '.') } | ForEach-Object { $_.Substring($t.Length + 1) } | Sort-Object) }
      # Videor (vu a BREDIS le 30/11) : PROMOTION = ID_ART, ID_PROMO, DD_PRO (debut), DF_PRO (fin), PVTTC_DEB, PA_NET_DEB, CODTH ; PROMO_MAG = ID_PROMO, ID_TIERS, FLGVALID, PVTTC_ENCOURS...
      function ColDate($t, $mot) { $exp = if ($mot -eq 'DEB') { @('DD_PRO', 'DD_PROMO', 'DATDEB', 'DATE_DEB', 'DATE_DEBUT', 'DAT_DEB') } else { @('DF_PRO', 'DF_PROMO', 'DATFIN', 'DATE_FIN', 'DAT_FIN') }
        foreach ($c in $exp) { if (ColOk $t $c) { return $c } }
        foreach ($c in (ColsDe $t)) { if ($c -match $mot -and $c -match 'DAT|DT|JOUR' -and $c -notmatch '^A[A-Z]*DAT|CRE|MAJ|MODIF|SAISIE') { return $c } }; return $null }
      function ColPrix($t) { $cs2 = ColsDe $t; foreach ($c in $cs2) { if ($c -match '^(PV|PX|PRIX)' -and $c -match 'PROMO|PRO') { return $c } }; foreach ($c in $cs2) { if ($c -match '^(PV|PX|PRIX)' -and $c -match 'TTC') { return $c } }; foreach ($c in $cs2) { if ($c -match '^(PV|PX|PRIX)') { return $c } }; return $null }
      function ColLib($t) { foreach ($c in (ColsDe $t)) { if ($c -match '^(LIB|DESIGN|NOM|DESCRIP)') { return $c } }; if (ColOk $t 'CODTH') { return 'CODTH' }; return $null }
      function DateSql($t, $c, $jours) {
        $ty = $typ[($t + '.' + $c).ToUpper()]; $d = (Get-Date).AddDays($jours)
        if ($ty -match 'date|time') { return "CAST('" + $d.ToString('yyyy-MM-dd') + "' AS date)" }
        if ($ty -match 'int|numeric|decimal') { return $d.ToString('yyyyMMdd') }
        return "'" + $d.ToString('yyyyMMdd') + "'"
      }
      $pT = @('PROMO_MAG', 'PROMOTION') | Where-Object { $tab.ContainsKey($_) }
      $promoLog = 'Promotions : colonnes ' + (($pT | ForEach-Object { $_ + ' = ' + ((ColsDe $_) -join ',') }) -join ' | ')
      $pApply = $null
      # 1) une table avec l'article ET les dates
      foreach ($t in $pT) {
        $dd = ColDate $t 'DEB'; $df = ColDate $t 'FIN'
        if ((ColOk $t 'ID_ART') -and $dd -and $df) {
          $px = ColPrix $t; $lb = ColLib $t
          $pApply = " OUTER APPLY (SELECT TOP 1 p.[$dd] AS PD, p.[$df] AS PF, " + $(if ($px) { "p.[$px]" } else { 'NULL' }) + ' AS PP, ' + $(if ($lb) { "p.[$lb]" } else { 'NULL' }) + " AS PL FROM [$t] p WHERE p.ID_ART = a.ID_ART AND p.[$df] >= " + (DateSql $t $df -1) + " ORDER BY CASE WHEN p.[$dd] <= " + (DateSql $t $dd 0) + " THEN 0 ELSE 1 END, p.[$dd]) pr"
          $promoLog += " -> retenu : $t ($dd / $df / prix $px)"; break
        }
      }
      # 2) l'article dans une table, les dates dans l'autre, reliees par un ID commun
      if (-not $pApply -and $pT.Count -eq 2) {
        foreach ($ta in $pT) {
          $tb2 = @($pT | Where-Object { $_ -ne $ta })[0]
          $dd = ColDate $tb2 'DEB'; $df = ColDate $tb2 'FIN'
          if (-not ((ColOk $ta 'ID_ART') -and $dd -and $df)) { continue }
          $com = @((ColsDe $ta) | Where-Object { $_ -like 'ID_*' -and $_ -notin @('ID_ART', 'ID_TIERS', 'ID_TIERS_MAG', 'ID_REFFOUR', 'ID_NOMEN') -and (ColOk $tb2 $_) })
          $k = @($com | Where-Object { $_ -match 'PROMO|OPE' }) + $com | Select-Object -First 1
          if (-not $k) { continue }
          $px = ColPrix $ta; $pxa = 'x'; if (-not $px) { $px = ColPrix $tb2; $pxa = 'p' }
          $lb = ColLib $tb2; $lba = 'p'; if (-not $lb) { $lb = ColLib $ta; $lba = 'x' }
          $pApply = " OUTER APPLY (SELECT TOP 1 p.[$dd] AS PD, p.[$df] AS PF, " + $(if ($px) { "$pxa.[$px]" } else { 'NULL' }) + ' AS PP, ' + $(if ($lb) { "$lba.[$lb]" } else { 'NULL' }) + " AS PL FROM [$ta] x JOIN [$tb2] p ON p.[$k] = x.[$k] WHERE x.ID_ART = a.ID_ART AND p.[$df] >= " + (DateSql $tb2 $df -1) + " ORDER BY CASE WHEN p.[$dd] <= " + (DateSql $tb2 $dd 0) + " THEN 0 ELSE 1 END, p.[$dd]) pr"
          $promoLog += " -> retenu : $ta + $tb2 par $k ($dd / $df / prix $px)"; break
        }
      }
      if ($pApply) {
        # essai de la requete seule avant de l'ajouter au fichier complet
        $tst = Lire $cs ("SELECT COUNT(*) AS N FROM ARTICLE a" + $pApply + " WHERE pr.PF IS NOT NULL")
        $promoLog += ', ' + [string]$tst.Rows[0].N + ' articles avec une promo en cours ou a venir'
        $from += $pApply
        $sel += 'pr.PD AS [PROMO_DEBUT]', 'pr.PF AS [PROMO_FIN]', 'pr.PP AS [PROMO_PV]', 'pr.PL AS [PROMO_LIBELLE]'
      } else { $promoLog += ' -> aucune table de promotion avec article et dates' ; $sel += 'NULL AS [PROMO_DEBUT]', 'NULL AS [PROMO_FIN]', 'NULL AS [PROMO_PV]', 'NULL AS [PROMO_LIBELLE]' }
    } catch { $promoLog += ' -> ERREUR ' + $_.Exception.Message; $sel += 'NULL AS [PROMO_DEBUT]', 'NULL AS [PROMO_FIN]', 'NULL AS [PROMO_PV]', 'NULL AS [PROMO_LIBELLE]' }
    Log $promoLog
    $ordA = if (ColOk 'ARTICLE' 'COD_ART') { ' ORDER BY a.COD_ART' } else { '' }
    $nomComplet = "ARTICLES-$magU-complet.csv"
    try {
      $n = Ecrire ('SELECT ' + ($sel -join ', ') + ' ' + $from + $ordA) (Join-Path $dosArt $nomComplet)
      $bilan += "$nomComplet $n articles"
    } catch { Log ('Articles : fichier complet non fait (' + $_.Exception.Message + ')') }

    # d) 30/11 : fournisseur de chaque code-barres -> articles-fournisseurs-videor.json dans les donnees de GESTAT (colonne Fournisseur)
    #    m = { code-barres : n° dans la liste f } ; le code-barres EAN13 est aussi mis sans son dernier chiffre (c'est ainsi qu'il apparait dans les ventes de la caisse)
    try {
      $ciG = @((Join-Path $env:APPDATA 'GES\GESTAT\donnees'), (Join-Path $env:APPDATA 'GESTAT\donnees')) | Where-Object { Test-Path $_ }
      if (-not $ciG) { throw 'dossier des donnees de GESTAT introuvable' }
      if (-not ((ColOk 'CODE_VENTE' 'ID_ART') -and (ColOk 'CODE_VENTE' 'EAN') -and (ColOk 'REFERFOU' 'ID_ART') -and (ColOk 'REFERFOU' 'ID_TIERS') -and (ColOk 'TIERS' 'ID_TIERS'))) { throw 'tables CODE_VENTE / REFERFOU / TIERS incompletes' }
      $tl = PC 'TIERS' @('RAISOC', 'NOM')
      $ordF = @()
      if ((ColOk 'REFERENCEMENT' 'ID_ART') -and (ColOk 'REFERENCEMENT' 'ID_REFFOUR') -and (ColOk 'REFERFOU' 'ID_REFFOUR')) { $ordF += 'CASE WHEN f.ID_REFFOUR = (SELECT TOP 1 x.ID_REFFOUR FROM REFERENCEMENT x WHERE x.ID_ART = c.ID_ART ' + $oR + ') THEN 0 ELSE 1 END' }
      if (ColOk 'REFERFOU' 'FLG_PRINCI') { $ordF += 'f.FLG_PRINCI DESC' }
      $obF = if ($ordF) { 'ORDER BY ' + ($ordF -join ', ') } else { '' }
      $TFo = Lire $cs ("SELECT LTRIM(RTRIM(CAST(c.EAN AS varchar(50)))) AS EAN, LTRIM(RTRIM(t.[$tl])) AS F FROM CODE_VENTE c OUTER APPLY (SELECT TOP 1 f.ID_TIERS FROM REFERFOU f WHERE f.ID_ART = c.ID_ART $obF) rf JOIN TIERS t ON t.ID_TIERS = rf.ID_TIERS")
      $fl = New-Object System.Collections.ArrayList; $fi = @{}; $sbm = New-Object System.Text.StringBuilder; $nm = 0; $vu = @{}
      foreach ($r in $TFo.Rows) {
        $e = ([string]$r.EAN) -replace '\s', ''; $fn = [string]$r.F
        if (-not $e -or -not $fn -or $e -notmatch '^\d+$') { continue }
        if (-not $fi.ContainsKey($fn)) { $fi[$fn] = $fl.Count; [void]$fl.Add($fn) }
        $ks = @($e); if ($e.Length -ge 8) { $ks += $e.Substring(0, $e.Length - 1) }
        foreach ($k in $ks) { if ($vu.ContainsKey($k)) { continue }; $vu[$k] = 1; if ($nm) { [void]$sbm.Append(',') }; [void]$sbm.Append('"' + $k + '":' + $fi[$fn]); $nm++ }
      }
      $fj = ($fl | ForEach-Object { '"' + ($_.Replace('\', '\\').Replace('"', '\"')) + '"' }) -join ','
      $jsF = '{"v":1,"quand":"' + (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss') + '","base":"' + $db + '","mag":"' + $mag + '","f":[' + $fj + '],"m":{' + $sbm.ToString() + '}}'
      $u8 = New-Object System.Text.UTF8Encoding($false)
      foreach ($d in $ciG) { $f = Join-Path $d 'articles-fournisseurs-videor.json'; [IO.File]::WriteAllText($f + '.tmp', $jsF, $u8); Move-Item -Force ($f + '.tmp') $f }
      $bilan += "fournisseurs GESTAT $nm codes ($($fl.Count) fournisseurs)"
    } catch { Log ('Articles : fournisseurs pour GESTAT non faits (' + $_.Exception.Message + ')') }

    # e) 30/11 : toute la base articles (le fichier complet ci-dessus) -> articles-videor.json dans les donnees de GESTAT (onglet Videor)
    #    { v, quand, base, mag, nb, cols:[noms des colonnes], rows:[[valeurs]] } ; nombres en vrais nombres, le reste en texte
    try {
      $ciG = @((Join-Path $env:APPDATA 'GES\GESTAT\donnees'), (Join-Path $env:APPDATA 'GESTAT\donnees')) | Where-Object { Test-Path $_ }
      if (-not $ciG) { throw 'dossier des donnees de GESTAT introuvable' }
      $fc = Join-Path $dosArt $nomComplet
      if (-not (Test-Path $fc)) { throw "$nomComplet absent" }
      $lg = [IO.File]::ReadAllLines($fc, [Text.Encoding]::UTF8)
      if ($lg.Count -lt 2) { throw "$nomComplet vide" }
      $cols = $lg[0].TrimStart([char]0xFEFF).Split(';')
      $nums = @('PV_TTC', 'PV_HT', 'ANCIEN_PV_TTC', 'PA_NET', 'PA_BRUT', 'TAUX_MARGE_HT', 'COLISAGE', 'PA_NET_FOURNISSEUR', 'PA_BRUT_FOURNISSEUR', 'PV_CONSEILLE_TTC', 'STOCK', 'PMP', 'DERNIER_PA', 'PERTES', 'POIDS', 'DLC_JOURS', 'NB_FOURNISSEURS', 'PROMO_PV')
      $isN = @($cols | ForEach-Object { $nums -contains $_ })
      $reN = New-Object Text.RegularExpressions.Regex '^-?\d+(,\d+)?$'
      $reC = New-Object Text.RegularExpressions.Regex '[\x00-\x1f]'
      $sbA = New-Object System.Text.StringBuilder (8MB)
      $nA = 0
      for ($i = 1; $i -lt $lg.Count; $i++) {
        if (-not $lg[$i]) { continue }
        $p = $lg[$i].Split(';')
        if ($nA) { [void]$sbA.Append(',') }
        [void]$sbA.Append('[')
        for ($j = 0; $j -lt $cols.Count; $j++) {
          if ($j) { [void]$sbA.Append(',') }
          $v = if ($j -lt $p.Count) { $p[$j].Trim() } else { '' }
          if ($v -eq '') { [void]$sbA.Append('null') }
          elseif ($isN[$j] -and $reN.IsMatch($v)) { [void]$sbA.Append($v.Replace(',', '.')) }
          else { [void]$sbA.Append('"' + $reC.Replace($v.Replace('\', '\\').Replace('"', '\"'), ' ') + '"') }
        }
        [void]$sbA.Append(']'); $nA++
      }
      $cj = ($cols | ForEach-Object { '"' + $_.Replace('"', '') + '"' }) -join ','
      $jsA = '{"v":1,"quand":"' + (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss') + '","base":"' + $db + '","mag":"' + $mag + '","nb":' + $nA + ',"cols":[' + $cj + '],"rows":[' + $sbA.ToString() + ']}'
      $u8A = New-Object System.Text.UTF8Encoding($false)
      foreach ($d in $ciG) { $f = Join-Path $d 'articles-videor.json'; [IO.File]::WriteAllText($f + '.tmp', $jsA, $u8A); Move-Item -Force ($f + '.tmp') $f }
      $bilan += "base articles GESTAT $nA articles"
    } catch { Log ('Articles : base articles pour GESTAT non faite (' + $_.Exception.Message + ')') }

    [IO.File]::WriteAllText($repere, ((Get-Date).ToString('dd/MM/yyyy HH:mm') + "`r`n" + ($bilan -join "`r`n")), $bom)
    Log ('Articles OK en ' + [int]((Get-Date) - $t0).TotalSeconds + ' s : ' + ($bilan -join ', '))
    }

    # c) fruits et legumes : tous les articles du fournisseur n° 2 « FRUITS ET LEGUMES » de Videor, a CHAQUE passage
    #    -> ARTICLES\FRUITS-LEGUMES-<MAG>.csv (pour controle) et fruits-legumes-videor.json dans les donnees de GESMAR
    try {
      if (-not ((ColOk 'REFERFOU' 'ID_ART') -and (ColOk 'REFERFOU' 'ID_TIERS') -and (ColOk 'TIERS' 'ID_TIERS'))) { throw 'tables REFERFOU / TIERS incompletes' }
      $tl = PC 'TIERS' @('RAISOC', 'NOM')
      $nomT = if ($tl) { "t.[$tl]" } else { "''" }
      # fournisseur n° 2 : code tiers = 2 (avec ou sans zeros devant) ; sinon nom « FRUITS ET LEGUMES »
      $T2 = $null
      if (ColOk 'TIERS' 'CODTIERS') { $T2 = Lire $cs "SELECT t.ID_TIERS, t.CODTIERS, $nomT AS NOM FROM TIERS t WHERE CASE WHEN LTRIM(RTRIM(CAST(t.CODTIERS AS varchar(50)))) <> '' AND LTRIM(RTRIM(CAST(t.CODTIERS AS varchar(50)))) NOT LIKE '%[^0-9]%' THEN CAST(LTRIM(RTRIM(CAST(t.CODTIERS AS varchar(50)))) AS bigint) END = 2" }
      if ((-not $T2 -or $T2.Rows.Count -lt 1) -and $tl) { $T2 = Lire $cs "SELECT t.ID_TIERS, '' AS CODTIERS, $nomT AS NOM FROM TIERS t WHERE $nomT LIKE '%FRUIT%LEGUM%'" }
      if (-not $T2 -or $T2.Rows.Count -lt 1) { throw 'fournisseur n° 2 FRUITS ET LEGUMES introuvable dans TIERS' }
      $ids = @($T2.Rows | ForEach-Object { "'" + ([string]$_.ID_TIERS).Replace("'", "''") + "'" }) -join ','
      $fourn = @($T2.Rows | ForEach-Object { ([string]$_.CODTIERS).Trim() + ' ' + ([string]$_.NOM).Trim() }) -join ' / '
      $sF = @((K 'a' 'ARTICLE' 'COD_ART' 'CODE'), (K 'a' 'ARTICLE' 'DESCRIP1' 'LIBELLE'))
      $fF = 'FROM ARTICLE a'
      if ((ColOk 'CODE_VENTE' 'ID_ART') -and (ColOk 'CODE_VENTE' 'EAN')) {
        $w3 = if (ColOk 'CODE_VENTE' 'DATSUP') { 'AND c.DATSUP IS NULL' } else { '' }
        $sF += "STUFF((SELECT ' ' + LTRIM(RTRIM(CAST(c.EAN AS varchar(50)))) FROM CODE_VENTE c WHERE c.ID_ART = a.ID_ART $w3 FOR XML PATH('')), 1, 1, '') AS [EANS]"
      } else { $sF += "NULL AS [EANS]" }
      if ($nk -and $nl -and (ColOk 'NOMENCLATURE' 'ID_NIVSUP') -and (ColOk 'ARTICLE' 'ID_NOMEN')) {
        $fF += ' LEFT JOIN NOMENCLATURE n1 ON n1.ID_NOMEN = a.ID_NOMEN LEFT JOIN NOMENCLATURE n2 ON n2.ID_NOMEN = n1.ID_NIVSUP LEFT JOIN NOMENCLATURE n3 ON n3.ID_NOMEN = n2.ID_NIVSUP'
        $sF += "n3.[$nl] AS [RAYON]", "n2.[$nl] AS [FAMILLE]"
      } else { $sF += 'NULL AS [RAYON]', 'NULL AS [FAMILLE]' }
      $sF += (K 'a' 'ARTICLE' 'TYPUNIT' 'UNITE')
      $pr = if (ColOk 'REFERFOU' 'FLG_PRINCI') { 'MAX(CAST(f.FLG_PRINCI AS varchar(10)))' } else { 'NULL' }
      $rfx = if (ColOk 'REFERFOU' 'REFFOUR') { 'MAX(f.REFFOUR)' } else { 'NULL' }
      $fF += " CROSS APPLY (SELECT $pr AS PRINCIPAL, $rfx AS REFFOUR FROM REFERFOU f WHERE f.ID_ART = a.ID_ART AND f.ID_TIERS IN ($ids) HAVING COUNT(*) > 0) q"
      $sF += 'q.PRINCIPAL AS [FOURNISSEUR_PRINCIPAL]', 'q.REFFOUR AS [REF_FOURNISSEUR]'
      if (ColOk 'REFERENCEMENT' 'ID_ART') {
        $fF += " OUTER APPLY (SELECT TOP 1 * FROM REFERENCEMENT x WHERE x.ID_ART = a.ID_ART $oR) r"
        $sF += (K 'r' 'REFERENCEMENT' 'PVTTC' 'PV_TTC'), (K 'r' 'REFERENCEMENT' 'PA_NET_MAG' 'PA_NET'), (K 'r' 'REFERENCEMENT' 'DEFERENCE' 'DEREFERENCE')
      } else { $sF += 'NULL AS [PV_TTC]', 'NULL AS [PA_NET]', 'NULL AS [DEREFERENCE]' }
      $oF = if (ColOk 'ARTICLE' 'COD_ART') { ' ORDER BY a.COD_ART' } else { '' }
      $sqlF = 'SELECT ' + ($sF -join ', ') + ' ' + $fF + $oF
      $nF = Ecrire $sqlF (Join-Path $dosArt "FRUITS-LEGUMES-$magU.csv")
      # liste pour GESMAR : codes Videor et codes-barres des articles F&L
      $TF = Lire $cs $sqlF
      $liste = @(); $codesF = @{}; $eansF = @{}
      foreach ($r in $TF.Rows) {
        $c = ([string]$r.CODE).Trim(); if ($c) { $codesF[$c] = 1 }
        $e = @(); if ($r.EANS -isnot [DBNull]) { $e = @(([string]$r.EANS).Split(' ') | Where-Object { $_ }) }
        foreach ($x in $e) { $eansF[$x] = 1 }
        $liste += [ordered]@{ code = $c; lib = ([string]$r.LIBELLE).Trim(); eans = $e; rayon = ([string]$r.RAYON).Trim() }
      }
      $oj = [ordered]@{ v = 1; quand = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); base = $db; mag = $mag; fournisseur = $fourn; nb = $liste.Count; codes = @($codesF.Keys); eans = @($eansF.Keys); articles = $liste }
      $jsonF = $oj | ConvertTo-Json -Compress -Depth 5
      $utf8F = New-Object System.Text.UTF8Encoding($false)
      $cibF = @((Join-Path $env:APPDATA 'GES\GESMAR\donnees'), (Join-Path $env:APPDATA 'GESMAR\donnees')) | Where-Object { Test-Path $_ }
      foreach ($d in $cibF) { $f = Join-Path $d 'fruits-legumes-videor.json'; [IO.File]::WriteAllText($f + '.tmp', $jsonF, $utf8F); Move-Item -Force ($f + '.tmp') $f }
      if ($Articles -or $vieux) { Log ("Fruits et legumes OK : fournisseur $fourn, $nF articles") }
    } catch { Log ('Fruits et legumes : ERREUR ' + $_.Exception.Message) }
  }
} catch { Log ('Articles : ERREUR ' + $_.Exception.Message) }

if ($echec) { exit 1 }
