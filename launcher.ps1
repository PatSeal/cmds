# cmds: start/stop the commands saved in commands.json from one window.
# Add or change commands with the "+ Add command" button and the pencil icon on each row.
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

$Root    = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgPath = Join-Path $Root 'commands.json'
$LogDir  = Join-Path $Root 'logs'
New-Item -ItemType Directory -Force $LogDir | Out-Null
$Procs   = @{}   # name -> process started by this window (kept to read its exit code)
$LogGen  = @{}   # name -> bumps on every start, so the live log view knows the file was restarted
$Started = @{}   # name -> start time

# ---------- data ----------
function Load-Commands {
  $script:Commands = New-Object Collections.ArrayList
  if (Test-Path $CfgPath) {
    $data = Get-Content $CfgPath -Raw | ConvertFrom-Json   # (no @() here: PowerShell 5.1 would wrap the whole list as one item)
    foreach ($c in $data) { if ($c) { [void]$script:Commands.Add($c) } }
  }
}

function Save-Commands {
  $out = foreach ($c in $script:Commands) {
    $o = [ordered]@{ name = $c.name; folder = $c.folder; command = $c.command }
    if ($c.group) { $o.group = "$($c.group)" }
    if ($c.shell -and $c.shell -ne 'cmd') { $o.shell = $c.shell }
    if ($c.sshKey) { $o.sshKey = $c.sshKey }
    if ($c.port)   { $o.port = [int]$c.port }
    if ($c.url)    { $o.url = $c.url }
    [pscustomobject]$o
  }
  $json = ConvertTo-Json -InputObject @($out) -Depth 3
  [IO.File]::WriteAllText($CfgPath, $json, (New-Object Text.UTF8Encoding $false))
}

# ---------- running commands ----------
# "sshKey": a folder (e.g. C:\Users\you\.ssh) or one key file. A folder is searched for
# id_ed25519, id_ecdsa, id_rsa (the PRIVATE key; the .pub stays on the server).
function Resolve-SshKey($path) {
  if (-not $path) { return $null }
  if (Test-Path $path -PathType Leaf) { return ($path -replace '\.pub$', '') }
  if (Test-Path $path -PathType Container) {
    foreach ($n in 'id_ed25519', 'id_ecdsa', 'id_rsa') {
      $f = Join-Path $path $n; if (Test-Path $f -PathType Leaf) { return $f }
    }
  }
  throw "No SSH key (id_ed25519 / id_ecdsa / id_rsa) found in: $path"
}

# The command box can hold several lines: they run in order, and it stops at the first one
# that fails. Empty lines and lines starting with # (notes) are skipped.
function Get-CommandLines($c) {
  $key = Resolve-SshKey $c.sshKey
  foreach ($line in ("$($c.command)" -split "\r?\n")) {
    $line = $line.Trim()
    if (-not $line -or $line.StartsWith('#')) { continue }
    if ($key -and $line -match '^ssh(\.exe)?\s') {
      $line = $line -replace '^ssh(\.exe)?\s', "ssh -i `"$key`" -o IdentitiesOnly=yes "
    }
    $line
  }
}

# ---------- shells ("Run with") ----------
# Looks for the shells this computer has. Only these show up in the Add / Edit form.
function Find-Shells {
  $found = [ordered]@{}
  if ($env:ComSpec -and (Test-Path $env:ComSpec)) { $found.cmd = @{ Label = 'Command Prompt (cmd)'; Short = 'cmd'; Path = $env:ComSpec } }
  $wp = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
  if (Test-Path $wp) { $found.powershell = @{ Label = 'Windows PowerShell'; Short = 'PowerShell'; Path = $wp } }
  $pw = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
  if (-not $pw -and (Test-Path "$env:ProgramFiles\PowerShell\7\pwsh.exe")) { $pw = "$env:ProgramFiles\PowerShell\7\pwsh.exe" }
  if ($pw) { $found.pwsh = @{ Label = 'PowerShell 7'; Short = 'PowerShell 7'; Path = $pw } }
  $bashCands = @()
  $git = (Get-Command git -ErrorAction SilentlyContinue).Source
  if ($git) { $bashCands += Join-Path (Split-Path (Split-Path $git)) 'bin\bash.exe' }
  $bashCands += "$env:ProgramFiles\Git\bin\bash.exe", "$env:LOCALAPPDATA\Programs\Git\bin\bash.exe"
  $gb = $bashCands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
  if ($gb) { $found.bash = @{ Label = 'Git Bash'; Short = 'Git Bash'; Path = $gb } }
  $wsl = "$env:WINDIR\System32\wsl.exe"
  if (Test-Path $wsl) {   # read installed Linux names from the registry (starting wsl.exe is slow);
    # Docker's own internal Linux (docker-desktop) is not for running your commands
    $distro = Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue |
      ForEach-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DistributionName } |
      Where-Object { $_ -and $_ -notlike 'docker-desktop*' } | Select-Object -First 1
    if ($distro) { $found.wsl = @{ Label = "WSL ($distro)"; Short = 'WSL'; Path = $wsl; Distro = $distro } }
  }
  $found
}

# Startup uses logs\shells.json (fast). The Add / Edit form looks again, so new installs show up there.
$ShellCache = Join-Path $LogDir 'shells.json'
function Get-Shells([switch]$Fresh) {
  if (-not $Fresh -and (Test-Path $ShellCache)) {
    try {
      $o = [ordered]@{}
      foreach ($p in (Get-Content $ShellCache -Raw | ConvertFrom-Json).PSObject.Properties) {
        $h = @{}; foreach ($q in $p.Value.PSObject.Properties) { $h[$q.Name] = $q.Value }
        if ($h.Path -and (Test-Path $h.Path)) { $o[$p.Name] = $h }
      }
      if ($o.Count) { return $o }
    } catch {}
  }
  $found = Find-Shells
  try { [IO.File]::WriteAllText($ShellCache, (ConvertTo-Json $found -Depth 3), (New-Object Text.UTF8Encoding $false)) } catch {}
  $found
}
$script:Shells = Get-Shells
$env:CHERE_INVOKING = '1'   # keeps Git Bash in the command's folder

function Get-ShellKey($c) { if ($c.shell) { "$($c.shell)" } else { 'cmd' } }

function ConvertTo-UnixPath($p, [switch]$Wsl) {
  $p = $p -replace '\\', '/'
  if ($p -match '^([A-Za-z]):(.*)$') { $p = $(if ($Wsl) { '/mnt/' } else { '/' }) + $matches[1].ToLower() + $matches[2] }
  $p
}

# Writes the steps into logs\<name>.run.<ext> for the chosen shell, then returns the line that runs it.
# Every shell: print "> step" before each step (when there are several), stop at the first step that fails.
function Write-RunScript($c, $lines) {
  $key = Get-ShellKey $c
  $sh = $script:Shells[$key]
  if (-not $sh) { throw "'$($c.name)' is set to run with '$key', which is not installed on this computer. Edit it and pick another shell." }
  $multi = @($lines).Count -gt 1
  $base = (Get-LogPath $c) -replace '\.log$', ''
  $b = New-Object Collections.Generic.List[string]
  switch ($key) {
    'cmd' {
      # "call" in front, so npm / npx / flutter (which are .cmd files) come back and the next step runs
      $b.Add('@echo off')
      foreach ($l in $lines) {
        if ($multi) { $b.Add('echo ^> ' + ($l -replace '%', '%%' -replace '([&|<>^()])', '^$1')) }
        if ($l -match '^(if|for|rem|@|\()') { $b.Add($l) } else { $b.Add("call $l") }
        $b.Add('if %errorlevel% neq 0 exit /b %errorlevel%')
      }
      $b.Add('exit /b 0')
      $file = "$base.run.cmd"
      $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
      [IO.File]::WriteAllLines($file, $b, $oem)
      return "`"$file`""
    }
    { $_ -in 'powershell', 'pwsh' } {
      $b.Add('$ErrorActionPreference = ''Stop''')
      $b.Add('try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}')
      $b.Add("Set-Location -LiteralPath '$($c.folder -replace "'", "''")'")
      foreach ($l in $lines) {
        if ($multi) { $b.Add("Write-Output '> $($l -replace "'", "''")'") }
        $b.Add('$global:LASTEXITCODE = 0')
        $b.Add("try { $l } catch { Write-Output (`"ERROR: `" + `$_.Exception.Message); exit 1 }")
        $b.Add('if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }')
      }
      $b.Add('exit 0')
      $file = "$base.run.ps1"
      [IO.File]::WriteAllLines($file, $b, (New-Object Text.UTF8Encoding $true))
      return "`"$($sh.Path)`" -NoProfile -ExecutionPolicy Bypass -File `"$file`""
    }
    { $_ -in 'bash', 'wsl' } {
      $isWsl = $key -eq 'wsl'
      $b.Add("cd '$((ConvertTo-UnixPath $c.folder -Wsl:$isWsl) -replace "'", "'\''")' || exit 1")
      foreach ($l in $lines) {
        if ($multi) { $b.Add("echo '> $($l -replace "'", "'\''")'") }
        $b.Add($l)
        $b.Add('rc=$?; if [ $rc -ne 0 ]; then exit $rc; fi')
      }
      $b.Add('exit 0')
      $file = "$base.run.sh"
      [IO.File]::WriteAllText($file, (($b -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
      if ($isWsl) { return "`"$($sh.Path)`" -d $($sh.Distro) -- bash `"$(ConvertTo-UnixPath $file -Wsl)`"" }
      return "`"$($sh.Path)`" `"$(ConvertTo-UnixPath $file)`""
    }
  }
}

function Get-LogPath($c) { Join-Path $LogDir (($c.name -replace '[^\w\-]', '_') + '.log') }

function Get-Listening { @([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | ForEach-Object Port) }

function Get-Status($c, $listen) {
  $p = $Procs[$c.name]
  $alive = $p -and -not $p.HasExited
  if ($c.port -and ($listen -contains [int]$c.port)) { 'Running' }
  elseif ($alive) { if ($c.port) { 'Starting' } else { 'Running' } }
  elseif ($p) {
    if ($c.port) { 'Exited' }                 # a server should not stop by itself
    elseif ($p.ExitCode -eq 0) { 'Done' }     # one-off command (e.g. git pull) finished OK
    else { 'Failed' }
  }
  else { 'Stopped' }
}

function Start-Cmd($c) {
  if ((Get-Status $c (Get-Listening)) -in 'Running', 'Starting') { return }
  $log = Get-LogPath $c
  try { $lines = @(Get-CommandLines $c) } catch {
    "=== $(Get-Date) NOT started: $($_.Exception.Message)" | Out-File $log -Encoding utf8
    throw
  }
  if (-not $lines) { throw "'$($c.name)' has no command to run." }
  if (-not (Test-Path $c.folder -PathType Container)) { throw "Folder not found: $($c.folder)" }
  $run = Write-RunScript $c $lines   # throws if the chosen shell is missing
  $head = if ($lines.Count -gt 1) { "$($lines.Count) steps" } else { $lines[0] }
  "=== $(Get-Date) start ($($script:Shells[(Get-ShellKey $c)].Label)): $head" | Out-File $log -Encoding utf8
  $p = Start-Process cmd.exe -ArgumentList "/s /c `"$run >> `"$log`" 2>&1`"" `
         -WorkingDirectory $c.folder -WindowStyle Hidden -PassThru
  $null = $p.Handle   # keep a handle so the exit code can be read later
  $Procs[$c.name] = $p
  $Started[$c.name] = Get-Date
  $LogGen[$c.name] = 1 + [int]$LogGen[$c.name]
}

function Stop-Cmd($c) {
  $p = $Procs[$c.name]
  if ($p -and -not $p.HasExited) { taskkill /T /F /PID $p.Id 2>$null | Out-Null }
  $Procs.Remove($c.name); $Started.Remove($c.name)
  if ($c.port) {  # also catches one started outside this window
    Get-NetTCPConnection -LocalPort $c.port -State Listen -ErrorAction SilentlyContinue | ForEach-Object {
      $owner = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
      if (-not $owner -or $owner.Id -eq $PID) { return }
      if (Test-Protected $owner.ProcessName) {
        "=== $(Get-Date) port $($c.port) belongs to $($owner.ProcessName) (Docker / WSL / Windows), so it was NOT stopped. Use that tool's own stop command (e.g. docker compose stop)." |
          Out-File (Get-LogPath $c) -Append -Encoding utf8
        return
      }
      taskkill /T /F /PID $owner.Id 2>$null | Out-Null
    }
  }
}

# Processes the launcher must never kill, even if they hold a command's port
function Test-Protected($procName) {
  $procName -match '^(com\.docker\..*|docker.*|Docker Desktop|wslrelay|wslhost|wslservice|vmmem.*|vmwp|System|Idle|svchost|lsass|services|wininit)$'
}

# ---------- shared look ----------
$Styles = @'
<Style x:Key="Btn" TargetType="Button">
  <Setter Property="Background" Value="White"/><Setter Property="Foreground" Value="#1F2937"/>
  <Setter Property="BorderBrush" Value="#D1D5DB"/><Setter Property="BorderThickness" Value="1"/>
  <Setter Property="Padding" Value="14,7"/><Setter Property="Cursor" Value="Hand"/>
  <Setter Property="Template"><Setter.Value>
    <ControlTemplate TargetType="Button">
      <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
              BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" Padding="{TemplateBinding Padding}">
        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
    </ControlTemplate>
  </Setter.Value></Setter>
  <Style.Triggers>
    <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#F3F4F6"/></Trigger>
    <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
  </Style.Triggers>
</Style>
<Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Btn}">
  <Setter Property="Background" Value="#2563EB"/><Setter Property="Foreground" Value="White"/>
  <Setter Property="BorderBrush" Value="#2563EB"/><Setter Property="FontWeight" Value="SemiBold"/>
  <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#1D4ED8"/></Trigger></Style.Triggers>
</Style>
<Style x:Key="Icon" TargetType="Button" BasedOn="{StaticResource Btn}">
  <Setter Property="Background" Value="Transparent"/><Setter Property="BorderThickness" Value="0"/>
  <Setter Property="Width" Value="32"/><Setter Property="Height" Value="32"/><Setter Property="Padding" Value="0"/>
  <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/><Setter Property="FontSize" Value="14"/>
  <Setter Property="Foreground" Value="#4B5563"/>
  <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#E8EDF5"/><Setter Property="Foreground" Value="#111827"/></Trigger></Style.Triggers>
</Style>
<Style x:Key="IconDanger" TargetType="Button" BasedOn="{StaticResource Icon}">
  <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#FDECEC"/><Setter Property="Foreground" Value="#DC2626"/></Trigger></Style.Triggers>
</Style>
<Style x:Key="Link" TargetType="Button">
  <Setter Property="Foreground" Value="#2563EB"/><Setter Property="Cursor" Value="Hand"/>
  <Setter Property="Template"><Setter.Value>
    <ControlTemplate TargetType="Button"><ContentPresenter VerticalAlignment="Center"/></ControlTemplate>
  </Setter.Value></Setter>
  <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="#1E40AF"/></Trigger></Style.Triggers>
</Style>
<Style x:Key="Nav" TargetType="Button" BasedOn="{StaticResource Btn}">
  <Setter Property="Background" Value="Transparent"/><Setter Property="BorderThickness" Value="0"/>
  <Setter Property="HorizontalContentAlignment" Value="Left"/><Setter Property="Padding" Value="12,9"/>
  <Setter Property="Margin" Value="8,1"/><Setter Property="Foreground" Value="#374151"/>
  <Setter Property="Template"><Setter.Value>
    <ControlTemplate TargetType="Button">
      <Border Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
        <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
      </Border>
    </ControlTemplate>
  </Setter.Value></Setter>
  <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#E8EDF5"/></Trigger></Style.Triggers>
</Style>
<Style x:Key="Field" TargetType="TextBox">
  <Setter Property="Padding" Value="8,7"/><Setter Property="BorderBrush" Value="#D1D5DB"/>
  <Setter Property="BorderThickness" Value="1"/><Setter Property="Background" Value="White"/>
  <Setter Property="Template"><Setter.Value>
    <ControlTemplate TargetType="TextBox">
      <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
              BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6">
        <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="#2563EB"/></Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Setter.Value></Setter>
</Style>
<Style x:Key="Pill" TargetType="RadioButton">
  <Setter Property="Margin" Value="0,0,8,8"/><Setter Property="Cursor" Value="Hand"/><Setter Property="Foreground" Value="#374151"/>
  <Setter Property="Template"><Setter.Value>
    <ControlTemplate TargetType="RadioButton">
      <Border x:Name="b" Background="White" BorderBrush="#D1D5DB" BorderThickness="1" CornerRadius="6" Padding="14,8">
        <ContentPresenter VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#F3F4F6"/></Trigger>
        <Trigger Property="IsChecked" Value="True">
          <Setter TargetName="b" Property="Background" Value="#EFF4FF"/><Setter TargetName="b" Property="BorderBrush" Value="#2563EB"/>
          <Setter Property="Foreground" Value="#1D4ED8"/><Setter Property="FontWeight" Value="SemiBold"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Setter.Value></Setter>
</Style>
<Style x:Key="Lbl" TargetType="TextBlock">
  <Setter Property="Margin" Value="0,14,0,6"/><Setter Property="FontWeight" Value="SemiBold"/>
  <Setter Property="Foreground" Value="#374151"/><Setter Property="FontSize" Value="12.5"/>
</Style>
<Style x:Key="Hint" TargetType="TextBlock">
  <Setter Property="Margin" Value="0,5,0,0"/><Setter Property="Foreground" Value="#6B7280"/>
  <Setter Property="FontSize" Value="11.5"/><Setter Property="TextWrapping" Value="Wrap"/>
</Style>
'@

function New-Window($xaml) {
  $xaml = $xaml.Replace('{{STYLES}}', $Styles)
  [Windows.Markup.XamlReader]::Parse($xaml)
}
$BrushCache = @{}
function B($hex) {
  $b = $BrushCache[$hex]
  if (-not $b) { $b = (New-Object Windows.Media.BrushConverter).ConvertFromString($hex); $b.Freeze(); $BrushCache[$hex] = $b }
  $b
}
$StyleCache = @{}
function Get-Style($name) { if (-not $StyleCache[$name]) { $StyleCache[$name] = $script:Main.FindResource($name) }; $StyleCache[$name] }
function Show-Error($msg) { [Windows.MessageBox]::Show($msg, 'cmds', 'OK', 'Warning') | Out-Null }
function Invoke-Safe([scriptblock]$sb) { try { & $sb } catch { Show-Error $_.Exception.Message } }

# ---------- Add / Edit form ----------
function Show-CommandDialog($existing, $presetGroup = '') {
  $script:Shells = Get-Shells -Fresh   # look again, in case a shell was installed or removed
  $d = New-Window @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="560" SizeToContent="Height" ResizeMode="NoResize" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="White" ShowInTaskbar="False">
  <Window.Resources>{{STYLES}}</Window.Resources>
  <DockPanel>
  <!-- footer: error message + Save / Cancel, always visible -->
  <Border DockPanel.Dock="Bottom" Background="White" BorderBrush="#E5E7EB" BorderThickness="0,1,0,0" Padding="28,12,28,16">
    <StackPanel>
      <Border x:Name="ErrBox" Background="#FEF2F2" BorderBrush="#FECACA" BorderThickness="1" CornerRadius="6" Padding="10,8" Margin="0,0,0,12" Visibility="Collapsed">
        <TextBlock x:Name="Err" Foreground="#B91C1C" TextWrapping="Wrap"/>
      </Border>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
        <Button x:Name="BCancel" Style="{StaticResource Btn}" Content="Cancel" IsCancel="True"/>
        <Button x:Name="BSave" Style="{StaticResource Primary}" Content="Save" IsDefault="True" Margin="8,0,0,0" MinWidth="90"/>
      </StackPanel>
    </StackPanel>
  </Border>
  <!-- fields: scroll when the screen is too short -->
  <ScrollViewer x:Name="FScroll" VerticalScrollBarVisibility="Auto">
  <StackPanel Margin="28,24,28,20">
    <TextBlock x:Name="Heading" FontSize="19" FontWeight="SemiBold" Foreground="#111827"/>
    <TextBlock Style="{StaticResource Hint}" Text="Saved to commands.json. Changes to a running command apply the next time you start it."/>

    <TextBlock Style="{StaticResource Lbl}" Text="Name"/>
    <TextBox x:Name="FName" Style="{StaticResource Field}"/>

    <TextBlock Style="{StaticResource Lbl}" Text="Group (optional)"/>
    <TextBox x:Name="FGroup" Style="{StaticResource Field}"/>
    <WrapPanel x:Name="FGroupPicks" Margin="0,8,0,-8"/>
    <TextBlock x:Name="FGroupHint" Style="{StaticResource Hint}" Text="Commands with the same group name are shown together and can be started or stopped together. Leave empty for no group."/>

    <TextBlock Style="{StaticResource Lbl}" Text="Folder (where the command runs)"/>
    <Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <TextBox x:Name="FFolder" Style="{StaticResource Field}"/>
      <Button x:Name="BFolder" Grid.Column="1" Style="{StaticResource Btn}" Content="Browse…" Margin="8,0,0,0"/>
    </Grid>

    <TextBlock Style="{StaticResource Lbl}" Text="Run with"/>
    <WrapPanel x:Name="FShell" Margin="0,0,0,-8"/>
    <TextBlock x:Name="FShellHint" Style="{StaticResource Hint}"/>

    <TextBlock Style="{StaticResource Lbl}" Text="Command"/>
    <TextBox x:Name="FCommand" Style="{StaticResource Field}" FontFamily="Consolas" TextWrapping="NoWrap"
             AcceptsReturn="True" MinHeight="96" MaxHeight="220" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
    <TextBlock Style="{StaticResource Hint}" Text="One command per line (press Enter for a new line). They run in order, and it stops if one fails. Lines starting with # are notes and are skipped."/>

    <TextBlock Style="{StaticResource Lbl}" Text="SSH key (optional)"/>
    <Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <TextBox x:Name="FKey" Style="{StaticResource Field}"/>
      <Button x:Name="BKeyFolder" Grid.Column="1" Style="{StaticResource Btn}" Content="Folder…" Margin="8,0,0,0"/>
      <Button x:Name="BKeyFile" Grid.Column="2" Style="{StaticResource Btn}" Content="File…" Margin="8,0,0,0"/>
    </Grid>
    <TextBlock Style="{StaticResource Hint}" Text="Only for commands that start with ssh. Paste your key folder (e.g. C:\Users\you\.ssh) or one key file. Leave empty to use your normal SSH settings."/>

    <Grid Margin="0,0,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="130"/><ColumnDefinition Width="14"/><ColumnDefinition/></Grid.ColumnDefinitions>
      <StackPanel><TextBlock Style="{StaticResource Lbl}" Text="Port (optional)"/><TextBox x:Name="FPort" Style="{StaticResource Field}"/></StackPanel>
      <StackPanel Grid.Column="2"><TextBlock Style="{StaticResource Lbl}" Text="URL to open (optional)"/><TextBox x:Name="FUrl" Style="{StaticResource Field}"/></StackPanel>
    </Grid>
    <TextBlock Style="{StaticResource Hint}" Text="The port is used to show Running / Stopped. Leave URL empty to use http://localhost:&lt;port&gt;."/>
  </StackPanel>
  </ScrollViewer>
  </DockPanel>
</Window>
'@
  $script:D = @{ Win = $d; Original = $existing }
  foreach ($n in 'Heading','FName','FGroup','FGroupPicks','FFolder','FShell','FShellHint','FCommand','FKey','FPort','FUrl','Err','ErrBox','BFolder','BKeyFolder','BKeyFile','BSave') { $script:D[$n] = $d.FindName($n) }
  if ($script:Main.IsVisible) { $d.Owner = $script:Main }
  $d.Icon = $script:Main.Icon
  # Never taller than the screen (minus the taskbar); the fields scroll instead
  $wa = [Windows.SystemParameters]::WorkArea
  $d.MaxHeight = $wa.Height - 24
  $d.Add_ContentRendered({
    $w = $script:D.Win; $wa = [Windows.SystemParameters]::WorkArea
    if ($w.Top + $w.ActualHeight -gt $wa.Bottom - 12) { $w.Top = $wa.Bottom - $w.ActualHeight - 12 }
    if ($w.Top -lt $wa.Top + 12) { $w.Top = $wa.Top + 12 }
  })

  # Group: prefill, and offer the existing groups as one-click buttons
  $script:D.FGroup.Text = if ($existing) { "$($existing.group)" } else { "$presetGroup" }
  $groups = @($script:Commands | ForEach-Object { "$($_.group)".Trim() } | Where-Object { $_ } | Select-Object -Unique)
  foreach ($gName in $groups) {
    $gb = New-Object Windows.Controls.Button
    $gb.Style = $d.FindResource('Btn'); $gb.Content = $gName; $gb.Tag = $gName
    $gb.Padding = '10,3'; $gb.FontSize = 12; $gb.Margin = '0,0,6,8'
    $gb.Add_Click({ param($sb, $e) $script:D.FGroup.Text = $sb.Tag })
    [void]$script:D.FGroupPicks.Children.Add($gb)
  }

  # "Run with": only the shells found on this computer (plus the saved one if it is missing here)
  $want = if ($existing) { Get-ShellKey $existing } else { 'cmd' }
  $pill = $d.FindResource('Pill')
  $opts = [ordered]@{}; foreach ($k in $script:Shells.Keys) { $opts[$k] = $script:Shells[$k].Label }
  if (-not $script:Shells.Contains($want)) { $opts[$want] = "$want (not found on this computer)" }
  foreach ($k in $opts.Keys) {
    $rb = New-Object Windows.Controls.RadioButton
    $rb.Style = $pill; $rb.GroupName = 'shell'; $rb.Content = $opts[$k]; $rb.Tag = $k
    if (-not $script:Shells.Contains($k)) { $rb.Foreground = B '#B91C1C' }
    if ($k -eq $want) { $rb.IsChecked = $true }
    [void]$script:D.FShell.Children.Add($rb)
  }
  $script:D.FShellHint.Text = "Found on this computer: $(($script:Shells.Values | ForEach-Object { $_.Label }) -join ', '). Each step is typed into this shell, so use its own commands (e.g. ls in Git Bash, Get-ChildItem in PowerShell)."
  if ($existing) {
    $d.Title = 'Edit command'; $script:D.Heading.Text = "Edit $($existing.name)"
    $script:D.FName.Text = $existing.name; $script:D.FFolder.Text = $existing.folder
    $script:D.FCommand.Text = $existing.command; $script:D.FKey.Text = "$($existing.sshKey)"
    $script:D.FPort.Text = "$($existing.port)"; $script:D.FUrl.Text = "$($existing.url)"
  } else {
    $d.Title = 'Add command'; $script:D.Heading.Text = 'Add command'
  }

  $script:D.BFolder.Add_Click({
    $f = New-Object Windows.Forms.FolderBrowserDialog
    if ($script:D.FFolder.Text -and (Test-Path $script:D.FFolder.Text)) { $f.SelectedPath = $script:D.FFolder.Text }
    if ($f.ShowDialog() -eq 'OK') { $script:D.FFolder.Text = $f.SelectedPath }
  })
  $script:D.BKeyFolder.Add_Click({
    $f = New-Object Windows.Forms.FolderBrowserDialog
    $f.SelectedPath = Join-Path $env:USERPROFILE '.ssh'
    if ($f.ShowDialog() -eq 'OK') { $script:D.FKey.Text = $f.SelectedPath }
  })
  $script:D.BKeyFile.Add_Click({
    $f = New-Object Microsoft.Win32.OpenFileDialog
    $f.InitialDirectory = Join-Path $env:USERPROFILE '.ssh'; $f.Filter = 'All files|*.*'
    if ($f.ShowDialog()) { $script:D.FKey.Text = $f.FileName }
  })
  $script:D.BSave.Add_Click({
    $D = $script:D
    $name = $D.FName.Text.Trim(); $folder = $D.FFolder.Text.Trim().Trim('"')
    $cmd = (($D.FCommand.Text -split "\r?\n") | ForEach-Object { $_.TrimEnd() }) -join "`n"
    $cmd = $cmd.Trim(); $key = $D.FKey.Text.Trim().Trim('"')
    $port = $D.FPort.Text.Trim(); $url = $D.FUrl.Text.Trim()
    $err = $null
    $others = @($script:Commands | Where-Object { $_ -ne $D.Original } | ForEach-Object { $_.name })
    if (-not $name) { $err = 'Give the command a name.' }
    elseif ($others -contains $name) { $err = "There is already a command called '$name'." }
    elseif (-not $folder) { $err = 'Choose the folder the command runs in.' }
    elseif (-not (Test-Path $folder -PathType Container)) { $err = "Folder not found: $folder" }
    elseif (-not $cmd) { $err = 'Type the command to run.' }
    elseif ($port -and -not ($port -match '^\d+$' -and [int]$port -ge 1 -and [int]$port -le 65535)) { $err = 'Port must be a number from 1 to 65535.' }
    elseif (-not $script:Shells.Contains(($picked = "$(($D.FShell.Children | Where-Object { $_.IsChecked } | Select-Object -First 1).Tag)"))) { $err = "'$picked' is not installed on this computer. Pick another option under Run with." }
    elseif ($key) { try { [void](Resolve-SshKey $key) } catch { $err = $_.Exception.Message } }
    if ($err) { $D.Err.Text = $err; $D.ErrBox.Visibility = 'Visible'; return }
    if (-not $url -and $port) { $url = "http://localhost:$port" }
    $o = [ordered]@{ name = $name; folder = $folder; command = $cmd }
    $grp = $D.FGroup.Text.Trim(); if ($grp) { $o.group = $grp }
    $shellKey = "$(($D.FShell.Children | Where-Object { $_.IsChecked } | Select-Object -First 1).Tag)"
    if ($shellKey -ne 'cmd') { $o.shell = $shellKey }
    if ($key)  { $o.sshKey = $key }
    if ($port) { $o.port = [int]$port }
    if ($url)  { $o.url = $url }
    $D.Win.Tag = [pscustomobject]$o
    $D.Win.DialogResult = $true
  })
  if ($d.ShowDialog()) { return $d.Tag } else { return $null }
}

# ---------- main window ----------
$script:Main = New-Window @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="cmds" Width="1040" Height="620" MinWidth="820" MinHeight="420"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="13" Background="White">
  <Window.Resources>{{STYLES}}</Window.Resources>
  <DockPanel>
    <!-- top bar -->
    <Border DockPanel.Dock="Top" Background="#0F1B2D" Height="52">
      <Grid Margin="18,0">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Image x:Name="AppLogo" Width="30" Height="30" RenderOptions.BitmapScalingMode="HighQuality"/>
          <TextBlock Text="cmds" Foreground="White" FontSize="15" FontWeight="SemiBold" Margin="10,0,0,0" VerticalAlignment="Center"/>
        </StackPanel>
        <Border HorizontalAlignment="Center" Width="380" Height="32" Background="#1C2B42" CornerRadius="6">
          <Grid Margin="10,0">
            <TextBlock Text="&#xE721;" FontFamily="Segoe MDL2 Assets" Foreground="#8A9BB5" VerticalAlignment="Center"/>
            <TextBlock x:Name="SearchHint" Text="Search commands" Foreground="#8A9BB5" Margin="24,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            <TextBox x:Name="Search" Margin="20,0,0,0" Background="Transparent" BorderThickness="0" Foreground="White"
                     CaretBrush="White" VerticalAlignment="Center" Padding="2,0"/>
          </Grid>
        </Border>
      </Grid>
    </Border>

    <!-- sidebar -->
    <Border DockPanel.Dock="Left" Width="210" Background="#F6F8FB" BorderBrush="#E5E7EB" BorderThickness="0,0,1,0">
      <StackPanel Margin="0,14,0,0">
        <Border Background="#E3EBFD" CornerRadius="6" Margin="8,1" Padding="12,9">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE756;" FontFamily="Segoe MDL2 Assets" Foreground="#1D4ED8" VerticalAlignment="Center"/>
            <TextBlock Text="Commands" Foreground="#1D4ED8" FontWeight="SemiBold" Margin="12,0,0,0"/>
          </StackPanel>
        </Border>
        <Button x:Name="NavLogs" Style="{StaticResource Nav}">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE8FD;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center"/>
            <TextBlock Text="Logs folder" Margin="12,0,0,0"/>
          </StackPanel>
        </Button>
        <Button x:Name="NavConfig" Style="{StaticResource Nav}">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE713;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center"/>
            <TextBlock Text="Config file" Margin="12,0,0,0"/>
          </StackPanel>
        </Button>
      </StackPanel>
    </Border>

    <!-- main -->
    <Grid>
    <Grid x:Name="ListPane" Margin="28,22,28,18">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition/></Grid.RowDefinitions>
      <Grid>
        <StackPanel>
          <TextBlock Text="Commands" FontSize="22" FontWeight="SemiBold" Foreground="#111827"/>
          <TextBlock x:Name="Summary" Foreground="#6B7280" Margin="0,4,0,0"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
          <Button x:Name="StartAll" Style="{StaticResource Btn}">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE768;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center"/><TextBlock Text="Start all" Margin="8,0,0,0"/></StackPanel>
          </Button>
          <Button x:Name="StopAll" Style="{StaticResource Btn}" Margin="8,0,0,0">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE71A;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center"/><TextBlock Text="Stop all" Margin="8,0,0,0"/></StackPanel>
          </Button>
          <Button x:Name="AddBtn" Style="{StaticResource Primary}" Margin="8,0,0,0">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE710;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center"/><TextBlock Text="Add command" Margin="8,0,0,0"/></StackPanel>
          </Button>
        </StackPanel>
      </Grid>

      <!-- table header -->
      <Border Grid.Row="1" Margin="0,20,0,0" BorderBrush="#E5E7EB" BorderThickness="0,0,0,1" Padding="12,0,12,9">
        <Grid TextElement.Foreground="#6B7280" TextElement.FontSize="12" TextElement.FontWeight="SemiBold">
          <Grid.ColumnDefinitions>
            <ColumnDefinition/><ColumnDefinition Width="120"/><ColumnDefinition Width="150"/><ColumnDefinition Width="100"/><ColumnDefinition Width="150"/>
          </Grid.ColumnDefinitions>
          <TextBlock Text="Name"/><TextBlock Grid.Column="1" Text="Status"/><TextBlock Grid.Column="2" Text="Port"/>
          <TextBlock Grid.Column="3" Text="Last started"/><TextBlock Grid.Column="4" Text="Actions" HorizontalAlignment="Right" Margin="0,0,8,0"/>
        </Grid>
      </Border>

      <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto">
        <StackPanel>
          <StackPanel x:Name="Rows"/>
          <StackPanel x:Name="Empty" HorizontalAlignment="Center" Margin="0,60,0,0" Visibility="Collapsed">
            <TextBlock Text="&#xE756;" FontFamily="Segoe MDL2 Assets" FontSize="34" Foreground="#C4CBD6" HorizontalAlignment="Center"/>
            <TextBlock x:Name="EmptyText" Text="No commands yet" FontSize="15" FontWeight="SemiBold" Foreground="#374151" Margin="0,12,0,4" HorizontalAlignment="Center"/>
            <TextBlock Text="Click Add command to save your first one." Foreground="#6B7280" HorizontalAlignment="Center"/>
          </StackPanel>
        </StackPanel>
      </ScrollViewer>
    </Grid>

    <!-- live log view -->
    <Grid x:Name="LogPane" Margin="28,22,28,18" Visibility="Collapsed">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition/></Grid.RowDefinitions>
      <Grid>
        <StackPanel Orientation="Horizontal">
          <Button x:Name="LogBack" Style="{StaticResource Icon}" Content="&#xE72B;" ToolTip="Back to commands (Esc)" VerticalAlignment="Top" Margin="-6,2,8,0"/>
          <StackPanel>
            <TextBlock x:Name="LogTitle" FontSize="22" FontWeight="SemiBold" Foreground="#111827"/>
            <StackPanel Orientation="Horizontal" Margin="0,6,0,0">
              <Ellipse x:Name="LogDot" Width="8" Height="8" VerticalAlignment="Center" Margin="0,0,8,0"/>
              <TextBlock x:Name="LogStatus" Foreground="#374151"/>
              <TextBlock x:Name="LogMeta" Foreground="#6B7280" Margin="10,0,0,0"/>
            </StackPanel>
          </StackPanel>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
          <Button x:Name="LogOpenUrl" Style="{StaticResource Btn}">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE8A7;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center"/><TextBlock Text="Open" Margin="8,0,0,0"/></StackPanel>
          </Button>
          <Button x:Name="LogToggle" Style="{StaticResource Primary}" Margin="8,0,0,0" MinWidth="96">
            <StackPanel Orientation="Horizontal"><TextBlock x:Name="LogToggleIcon" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center"/><TextBlock x:Name="LogToggleText" Margin="8,0,0,0"/></StackPanel>
          </Button>
        </StackPanel>
      </Grid>

      <Grid Grid.Row="1" Margin="0,20,0,10">
        <Border BorderBrush="#E5E7EB" BorderThickness="0,0,0,1"/>
        <Border BorderBrush="#2563EB" BorderThickness="0,0,0,2" HorizontalAlignment="Left" Padding="2,0,2,8">
          <TextBlock Text="Logs" FontWeight="SemiBold" Foreground="#1D4ED8"/>
        </Border>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,-6,0,0">
          <CheckBox x:Name="LogFollow" Content="Auto-scroll" IsChecked="True" VerticalAlignment="Center" Foreground="#374151"/>
          <Button x:Name="LogClear" Style="{StaticResource Btn}" Content="Clear" Padding="12,4" ToolTip="Clear the view (the log file is kept)" Margin="10,0,0,0"/>
          <Button x:Name="LogNotepad" Style="{StaticResource Btn}" Content="Notepad" Padding="12,4" Margin="6,0,0,0" ToolTip="Open the full log in Notepad"/>
        </StackPanel>
      </Grid>

      <Border Grid.Row="2" Background="#0F172A" CornerRadius="8">
        <Grid>
          <TextBox x:Name="LogBox" IsReadOnly="True" Background="Transparent" Foreground="#E2E8F0" BorderThickness="0"
                   FontFamily="Consolas" FontSize="12.5" Padding="14,12" TextWrapping="Wrap"
                   VerticalScrollBarVisibility="Auto" CaretBrush="#E2E8F0" SelectionBrush="#3B82F6"/>
          <TextBlock x:Name="LogEmpty" Foreground="#64748B" FontFamily="Consolas" Margin="18,14" IsHitTestVisible="False"
                     Text="Waiting for output…"/>
        </Grid>
      </Border>
    </Grid>
    </Grid>
  </DockPanel>
</Window>
'@
# App icon: title bar, taskbar and the logo in the top bar (the app still opens if the file is missing)
try {
  $ico = [Windows.Media.Imaging.BitmapDecoder]::Create([Uri](Join-Path $Root 'cmds.ico'), 'None', 'OnLoad')
  $script:Main.Icon = $ico.Frames[0]   # Windows picks the right size from the same file
  $script:Main.FindName('AppLogo').Source = $ico.Frames | Sort-Object PixelWidth | Where-Object { $_.PixelWidth -ge 64 } | Select-Object -First 1
} catch {}
$UI = @{}
foreach ($n in 'Search','SearchHint','NavLogs','NavConfig','Summary','StartAll','StopAll','AddBtn','Rows','Empty','EmptyText','ListPane','LogPane','LogBack','LogTitle','LogDot','LogStatus','LogMeta','LogOpenUrl','LogToggle','LogToggleIcon','LogToggleText','LogFollow','LogClear','LogNotepad','LogBox','LogEmpty') { $UI[$n] = $script:Main.FindName($n) }
$script:RowRefs = @()

function New-Icon($glyph, $tip, $tag, $style = 'Icon') {
  $b = New-Object Windows.Controls.Button
  $b.Style = Get-Style $style; $b.Content = $glyph; $b.ToolTip = $tip; $b.Tag = $tag
  $b.Margin = '2,0,0,0'; $b
}

function New-Text($text, $size = 13, $color = '#111827') {
  $t = New-Object Windows.Controls.TextBlock
  $t.Text = $text; $t.FontSize = $size; $t.Foreground = B $color; $t.VerticalAlignment = 'Center'; $t
}

# Long names: give the name text only the room the column has left, so "..." shows instead of cutting it off
function Set-FitName($panel, $nameIndex) {
  $panel.Add_SizeChanged({ param($s, $e)
    $row = if ($s.Children[0] -is [Windows.Controls.Panel]) { $s.Children[0] } else { $s }
    $idx = [int]$row.Tag
    $used = 0
    for ($i = 0; $i -lt $row.Children.Count; $i++) {
      if ($i -ne $idx) { $ch = $row.Children[$i]; $used += $ch.ActualWidth + $ch.Margin.Left + $ch.Margin.Right }
    }
    $row.Children[$idx].MaxWidth = [Math]::Max(40, $s.ActualWidth - $used - 6)
  })
}

function New-Row($c, $inGroup = $false) {
  $g = New-Object Windows.Controls.Grid
  foreach ($w in @([Windows.GridLength]::new(1, 'Star'), 120, 150, 100, 150)) {
    $cd = New-Object Windows.Controls.ColumnDefinition
    $cd.Width = if ($w -is [Windows.GridLength]) { $w } else { [Windows.GridLength]::new($w) }
    $g.ColumnDefinitions.Add($cd)
  }
  # name + command
  $nameBox = New-Object Windows.Controls.StackPanel
  $nameBox.VerticalAlignment = 'Center'; $nameBox.Margin = '0,0,16,0'
  $top = New-Object Windows.Controls.StackPanel; $top.Orientation = 'Horizontal'
  $n = New-Text $c.name 13.5; $n.FontWeight = 'SemiBold'; $n.TextTrimming = 'CharacterEllipsis'; $top.Tag = 0; [void]$top.Children.Add($n)
  $shKey = Get-ShellKey $c
  if ($shKey -ne 'cmd') {   # show which shell runs it (red if this computer does not have it)
    $ok = $script:Shells.Contains($shKey)
    $tagS = New-Object Windows.Controls.Border
    $tagS.Background = B $(if ($ok) { '#ECFDF5' } else { '#FEF2F2' }); $tagS.CornerRadius = 4; $tagS.Padding = '6,1'; $tagS.Margin = '8,0,0,0'
    $tagS.Child = New-Text $(if ($ok) { $script:Shells[$shKey].Short } else { "$shKey (missing)" }) 11 $(if ($ok) { '#047857' } else { '#B91C1C' })
    [void]$top.Children.Add($tagS)
  }
  if ($c.sshKey) {
    $tagB = New-Object Windows.Controls.Border
    $tagB.Background = B '#EEF2FF'; $tagB.CornerRadius = 4; $tagB.Padding = '6,1'; $tagB.Margin = '8,0,0,0'
    $tagB.Child = New-Text 'SSH key' 11 '#4338CA'; [void]$top.Children.Add($tagB)
  }
  [void]$nameBox.Children.Add($top)
  Set-FitName $nameBox 0
  $cmdLines = @("$($c.command)" -split "\r?\n" | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') })
  $subText = if ($cmdLines.Count -gt 1) { "$($cmdLines[0].Trim())   (+$($cmdLines.Count - 1) more steps)" } else { "$($cmdLines[0])".Trim() }
  $sub = New-Text $subText 11.5 '#6B7280'
  $sub.FontFamily = 'Consolas'; $sub.TextTrimming = 'CharacterEllipsis'; $sub.Margin = '0,3,0,0'
  [void]$nameBox.Children.Add($sub)
  $nameBox.ToolTip = "Click to see live logs`n`nFolder:  $($c.folder)`nCommand:`n  " + ("$($c.command)" -replace "\r?\n", "`n  ")
  $nameBox.Tag = $c; $nameBox.Cursor = 'Hand'; $nameBox.Background = [Windows.Media.Brushes]::Transparent
  $nameBox.Add_MouseLeftButtonUp({ param($s, $e) Invoke-Safe { Show-LogView $s.Tag } })
  [Windows.Controls.Grid]::SetColumn($nameBox, 0); [void]$g.Children.Add($nameBox)

  # status
  $st = New-Object Windows.Controls.StackPanel; $st.Orientation = 'Horizontal'; $st.VerticalAlignment = 'Center'
  $dot = New-Object Windows.Shapes.Ellipse; $dot.Width = 8; $dot.Height = 8; $dot.Margin = '0,0,8,0'
  $stText = New-Text '' 13 '#374151'
  [void]$st.Children.Add($dot); [void]$st.Children.Add($stText)
  [Windows.Controls.Grid]::SetColumn($st, 1); [void]$g.Children.Add($st)

  # port link
  if ($c.port) {
    $link = New-Object Windows.Controls.Button
    $link.Style = Get-Style 'Link'; $link.Tag = $c; $link.VerticalAlignment = 'Center'
    $link.HorizontalAlignment = 'Left'; $link.ToolTip = "Open $(if ($c.url) { $c.url } else { "http://localhost:$($c.port)" })"
    $lp = New-Object Windows.Controls.StackPanel; $lp.Orientation = 'Horizontal'
    $lt = New-Object Windows.Controls.TextBlock; $lt.Text = "localhost:$($c.port)"; $lt.TextDecorations = 'Underline'
    $li = New-Object Windows.Controls.TextBlock; $li.Text = [char]0xE8A7; $li.FontFamily = 'Segoe MDL2 Assets'; $li.FontSize = 11; $li.Margin = '6,1,0,0'
    [void]$lp.Children.Add($lt); [void]$lp.Children.Add($li); $link.Content = $lp
    $link.Add_Click({ param($s, $e) Invoke-Safe { Start-Process $(if ($s.Tag.url) { $s.Tag.url } else { "http://localhost:$($s.Tag.port)" }) } })
    $portCell = $link
  } else { $portCell = New-Text '—' 13 '#9CA3AF' }
  [Windows.Controls.Grid]::SetColumn($portCell, 2); [void]$g.Children.Add($portCell)

  # last started
  $startedText = New-Text '—' 13 '#6B7280'
  [Windows.Controls.Grid]::SetColumn($startedText, 3); [void]$g.Children.Add($startedText)

  # actions
  $act = New-Object Windows.Controls.StackPanel; $act.Orientation = 'Horizontal'; $act.HorizontalAlignment = 'Right'
  $toggle = New-Icon ([char]0xE768) 'Start' $c
  $toggle.Add_Click({ param($s, $e) Invoke-Safe {
    if ((Get-Status $s.Tag (Get-Listening)) -in 'Running', 'Starting') { Stop-Cmd $s.Tag } else { Start-Cmd $s.Tag }
    Update-Status } })
  $logB = New-Icon ([char]0xE8FD) 'View log' $c
  $logB.Add_Click({ param($s, $e) Invoke-Safe { Show-LogView $s.Tag } })
  $editB = New-Icon ([char]0xE70F) 'Edit' $c
  $editB.Add_Click({ param($s, $e) Invoke-Safe { Edit-Command $s.Tag } })
  $delB = New-Icon ([char]0xE74D) 'Remove' $c 'IconDanger'
  $delB.Add_Click({ param($s, $e) Invoke-Safe { Remove-Command $s.Tag } })
  foreach ($x in $toggle, $logB, $editB, $delB) { [void]$act.Children.Add($x) }
  [Windows.Controls.Grid]::SetColumn($act, 4); [void]$g.Children.Add($act)

  $row = New-Object Windows.Controls.Border
  $row.Child = $g; $row.BorderBrush = B '#EEF0F3'; $row.BorderThickness = '0,0,0,1'
  $row.Padding = if ($inGroup) { '44,11,12,11' } else { '12,11' }
  $row.Background = [Windows.Media.Brushes]::Transparent
  $row.Add_MouseEnter({ param($s, $e) $s.Background = B '#F7F9FC' })
  $row.Add_MouseLeave({ param($s, $e) $s.Background = [Windows.Media.Brushes]::Transparent })

  $script:RowRefs += [pscustomobject]@{ Cmd = $c; Row = $row; Dot = $dot; Text = $stText; Toggle = $toggle; Started = $startedText; Group = $(if ($inGroup) { "$($c.group)" } else { $null }); Last = $null }
  $row
}

# ---------- groups ----------
$script:Collapsed = @{}   # group name -> $true when folded

function Get-GroupCmds($name) { @($script:Commands | Where-Object { "$($_.group)" -eq $name }) }

function New-GroupRow($name) {
  $g = New-Object Windows.Controls.Grid
  foreach ($w in @([Windows.GridLength]::new(1, 'Star'), 120, 150, 100, 150)) {
    $cd = New-Object Windows.Controls.ColumnDefinition
    $cd.Width = if ($w -is [Windows.GridLength]) { $w } else { [Windows.GridLength]::new($w) }
    $g.ColumnDefinitions.Add($cd)
  }
  $left = New-Object Windows.Controls.StackPanel; $left.Orientation = 'Horizontal'; $left.VerticalAlignment = 'Center'
  $chev = New-Text '' 11 '#6B7280'; $chev.FontFamily = 'Segoe MDL2 Assets'; $chev.Width = 18
  $ico = New-Object Windows.Controls.Border
  $ico.Background = B '#DBEAFE'; $ico.CornerRadius = 6; $ico.Width = 26; $ico.Height = 26; $ico.Margin = '2,0,10,0'
  $icoT = New-Text ([string][char]0xE7B8) 13 '#1D4ED8'; $icoT.FontFamily = 'Segoe MDL2 Assets'; $icoT.HorizontalAlignment = 'Center'
  $ico.Child = $icoT
  $nm = New-Text $name 14; $nm.FontWeight = 'SemiBold'; $nm.TextTrimming = 'CharacterEllipsis'
  $cnt = New-Text '' 11.5 '#4B5563'; $cntB = New-Object Windows.Controls.Border; $cntB.Background = B '#E5E7EB'; $cntB.CornerRadius = 9; $cntB.Padding = '7,0'; $cntB.Margin = '8,0,0,0'; $cntB.VerticalAlignment = 'Center'; $cntB.Child = $cnt
  foreach ($x in $chev, $ico, $nm, $cntB) { [void]$left.Children.Add($x) }
  $left.Tag = 2; $left.Margin = '0,0,16,0'; Set-FitName $left 2
  [Windows.Controls.Grid]::SetColumn($left, 0); [void]$g.Children.Add($left)

  $st = New-Object Windows.Controls.StackPanel; $st.Orientation = 'Horizontal'; $st.VerticalAlignment = 'Center'
  $dot = New-Object Windows.Shapes.Ellipse; $dot.Width = 8; $dot.Height = 8; $dot.Margin = '0,0,8,0'
  $stText = New-Text '' 13 '#374151'
  [void]$st.Children.Add($dot); [void]$st.Children.Add($stText)
  [Windows.Controls.Grid]::SetColumn($st, 1); [void]$g.Children.Add($st)

  $act = New-Object Windows.Controls.StackPanel; $act.Orientation = 'Horizontal'; $act.HorizontalAlignment = 'Right'
  $toggle = New-Icon ([char]0xE768) 'Start group' $name
  $toggle.Add_Click({ param($s, $e) Invoke-Safe { Switch-Group $s.Tag } })
  $addB = New-Icon ([char]0xE710) 'Add a command to this group' $name
  $addB.Add_Click({ param($s, $e) Invoke-Safe { Add-Command $s.Tag } })
  [void]$act.Children.Add($toggle); [void]$act.Children.Add($addB)
  [Windows.Controls.Grid]::SetColumn($act, 4); [void]$g.Children.Add($act)

  $row = New-Object Windows.Controls.Border
  $row.Child = $g; $row.Padding = '12,9'; $row.Margin = '0,6,0,0'
  $row.Background = B '#F6F8FB'; $row.BorderBrush = B '#E5E7EB'; $row.BorderThickness = '0,0,0,1'
  $row.CornerRadius = '6,6,0,0'; $row.Cursor = 'Hand'; $row.Tag = $name
  $row.ToolTip = 'Click to fold or unfold this group'
  $row.Add_MouseEnter({ param($s, $e) $s.Background = B '#EEF2F8' })
  $row.Add_MouseLeave({ param($s, $e) $s.Background = B '#F6F8FB' })
  $row.Add_MouseLeftButtonUp({ param($s, $e)
    if ($e.OriginalSource -is [Windows.Controls.Button] -or $e.Source -is [Windows.Controls.Button]) { return }
    $script:Collapsed[$s.Tag] = -not $script:Collapsed[$s.Tag]; Apply-Filter })

  $script:GroupRefs += [pscustomobject]@{ Name = $name; Row = $row; Chev = $chev; Count = $cnt; Dot = $dot; Text = $stText; Toggle = $toggle; Last = $null }
  $row
}

function Get-GroupState($name, $listen, $known = $null) {
  $cmds = Get-GroupCmds $name
  $st = @($cmds | ForEach-Object { if ($known -and $known.ContainsKey($_.name)) { $known[$_.name] } else { Get-Status $_ $listen } })
  $run = @($st | Where-Object { $_ -in 'Running', 'Starting' }).Count
  $bad = @($st | Where-Object { $_ -in 'Failed', 'Exited' }).Count
  $n = $cmds.Count
  $look = if ($run -eq $n -and $n) { @('#16A34A', 'Running') }
          elseif ($run) { @('#16A34A', "Running ($run/$n)") }
          elseif ($bad) { @('#DC2626', "$bad failed") }
          else { @('#9CA3AF', 'Stopped') }
  [pscustomobject]@{ Total = $n; Running = $run; Color = $look[0]; Text = $look[1] }
}

function Switch-Group($name) {
  $cmds = Get-GroupCmds $name
  $state = Get-GroupState $name (Get-Listening)
  if ($state.Running) { foreach ($c in $cmds) { Stop-Cmd $c } }
  else {   # start in list order (e.g. database before backend)
    $errs = foreach ($c in $cmds) { try { Start-Cmd $c } catch { "$($c.name): $($_.Exception.Message)" } }
    if ($errs) { Show-Error ($errs -join "`n") }
  }
  Update-Status
}

function Add-Command($presetGroup = '') {
  $new = Show-CommandDialog $null $presetGroup
  if ($new) {
    if ($new.group) { $script:Collapsed[$new.group] = $false }
    [void]$script:Commands.Add($new); Save-Commands; Build-Rows
  }
}

$StatusLook = @{
  Running  = @('#16A34A', 'Running')
  Starting = @('#F59E0B', 'Starting…')
  Exited   = @('#DC2626', 'Exited')
  Done     = @('#2563EB', 'Done')
  Failed   = @('#DC2626', 'Failed')
  Stopped  = @('#9CA3AF', 'Stopped')
}

function Update-Status {
  $listen = Get-Listening; $running = 0; $known = @{}
  $today = (Get-Date).Date
  foreach ($r in $script:RowRefs) {
    $s = Get-Status $r.Cmd $listen
    $known[$r.Cmd.name] = $s
    if ($s -in 'Running', 'Starting') { $running++ }
    $t = $Started[$r.Cmd.name]
    $key = "$s|$t"
    if ($r.Last -eq $key) { continue }   # nothing changed: leave the screen alone
    $r.Last = $key
    $r.Dot.Fill = B $StatusLook[$s][0]; $r.Text.Text = $StatusLook[$s][1]
    $r.Text.ToolTip = switch ($s) {
      'Exited' { 'It stopped by itself. Open the log to see why.' }
      'Failed' { "Finished with an error (code $($Procs[$r.Cmd.name].ExitCode)). Open the log to see why." }
      'Done'   { 'Finished successfully.' }
      default  { $null } }
    $on = $s -in 'Running', 'Starting'
    $r.Toggle.Content = if ($on) { [char]0xE71A } else { [char]0xE768 }
    $r.Toggle.ToolTip = if ($on) { 'Stop' } else { 'Start' }
    $r.Started.Text = if ($t) { if ($t.Date -eq $today) { $t.ToString('h:mm tt') } else { $t.ToString('d MMM h:mm tt') } } else { '—' }
  }
  foreach ($gr in $script:GroupRefs) {
    $gs = Get-GroupState $gr.Name $listen $known
    $key = "$($gs.Total)|$($gs.Text)"
    if ($gr.Last -eq $key) { continue }
    $gr.Last = $key
    $gr.Dot.Fill = B $gs.Color; $gr.Text.Text = $gs.Text
    $gr.Count.Text = "$($gs.Total)"; $gr.Count.ToolTip = "$($gs.Total) command$(if ($gs.Total -ne 1) { 's' }) in this group"
    $gr.Toggle.Content = if ($gs.Running) { [char]0xE71A } else { [char]0xE768 }
    $gr.Toggle.ToolTip = if ($gs.Running) { 'Stop every command in this group' } else { 'Start every command in this group (in list order)' }
  }
  $total = $script:Commands.Count
  $nGroups = @($script:GroupRefs).Count
  $sum = "$total command$(if ($total -ne 1) { 's' })$(if ($nGroups) { " · $nGroups group$(if ($nGroups -ne 1) { 's' })" }) · $running running"; if ($UI.Summary.Text -ne $sum) { $UI.Summary.Text = $sum }
}

function Apply-Filter {
  $q = $UI.Search.Text.Trim()
  $UI.SearchHint.Visibility = if ($q) { 'Collapsed' } else { 'Visible' }
  $shown = 0; $groupHit = @{}
  foreach ($r in $script:RowRefs) {
    $match = (-not $q) -or ($r.Cmd.name -like "*$q*") -or ($r.Cmd.command -like "*$q*") -or ($r.Group -and $r.Group -like "*$q*")
    if ($match) { $shown++; if ($r.Group) { $groupHit[$r.Group] = $true } }
    $folded = $r.Group -and $script:Collapsed[$r.Group] -and -not $q   # searching unfolds groups
    $r.Row.Visibility = if ($match -and -not $folded) { 'Visible' } else { 'Collapsed' }
  }
  foreach ($gr in $script:GroupRefs) {
    $gr.Row.Visibility = if ($groupHit[$gr.Name]) { 'Visible' } else { 'Collapsed' }
    $open = $q -or -not $script:Collapsed[$gr.Name]
    $gr.Chev.Text = if ($open) { [char]0xE70D } else { [char]0xE76C }
  }
  $UI.Empty.Visibility = if ($shown -eq 0) { 'Visible' } else { 'Collapsed' }
  $UI.EmptyText.Text = if ($script:Commands.Count -eq 0) { 'No commands yet' } else { 'No commands match your search' }
}

function Build-Rows {
  $UI.Rows.Children.Clear(); $script:RowRefs = @(); $script:GroupRefs = @()
  $done = @{}
  foreach ($c in $script:Commands) {
    $gName = "$($c.group)".Trim()
    if (-not $gName) { [void]$UI.Rows.Children.Add((New-Row $c)); continue }
    if ($done[$gName]) { continue }
    $done[$gName] = $true
    [void]$UI.Rows.Children.Add((New-GroupRow $gName))
    foreach ($m in (Get-GroupCmds $gName)) { [void]$UI.Rows.Children.Add((New-Row $m $true)) }
  }
  Apply-Filter; Update-Status
}

function Edit-Command($c) {
  $new = Show-CommandDialog $c
  if (-not $new) { return }
  $i = $script:Commands.IndexOf($c)
  if ($new.name -ne $c.name) {  # keep tracking a running command after a rename
    foreach ($h in $Procs, $Started, $LogGen) { if ($h.ContainsKey($c.name)) { $h[$new.name] = $h[$c.name]; $h.Remove($c.name) } }
  }
  $script:Commands[$i] = $new
  Save-Commands; Build-Rows
}

function Remove-Command($c) {
  $ans = [Windows.MessageBox]::Show("Remove '$($c.name)' from the list?`n`nIf it is running it will be stopped first.", 'Remove command', 'YesNo', 'Question')
  if ($ans -ne 'Yes') { return }
  Stop-Cmd $c
  $script:Commands.Remove($c)
  Save-Commands; Build-Rows
}

# ---------- live log view ----------
$script:LogView = $null   # @{ Cmd; Path; Pos; Gen } while the log screen is open

function Show-LogView($c) {
  $script:LogView = @{ Cmd = $c; Path = (Get-LogPath $c); Pos = 0; Gen = $LogGen[$c.name] }
  $UI.LogTitle.Text = $c.name
  $UI.LogBox.Clear()
  $UI.LogOpenUrl.Visibility = if ($c.port -or $c.url) { 'Visible' } else { 'Collapsed' }
  $UI.ListPane.Visibility = 'Collapsed'; $UI.LogPane.Visibility = 'Visible'
  Update-LogView
  $logTimer.Start()
}

function Hide-LogView {
  $logTimer.Stop()
  $script:LogView = $null
  $UI.LogPane.Visibility = 'Collapsed'; $UI.ListPane.Visibility = 'Visible'
  Update-Status
}

$AnsiCodes = [regex]'\x1B\[[0-9;?]*[ -/]*[@-~]'   # colour codes some tools print

function Read-NewLog {
  $v = $script:LogView
  if ($v.Gen -ne $LogGen[$v.Cmd.name]) {   # command was (re)started: read the new log from the top
    $v.Gen = $LogGen[$v.Cmd.name]; $v.Pos = 0; $UI.LogBox.Clear()
  }
  if (-not (Test-Path $v.Path)) { return }
  $fs = [IO.File]::Open($v.Path, 'Open', 'Read', 'ReadWrite')   # the command is still writing to it
  try {
    if ($fs.Length -lt $v.Pos) { $v.Pos = 0; $UI.LogBox.Clear() }
    if ($fs.Length -eq $v.Pos) { return }
    if ($v.Pos -eq 0 -and $fs.Length -gt 65536) {   # big log: show only the end (Notepad has all of it)
      $v.Pos = $fs.Length - 65536
      $UI.LogBox.AppendText("... older lines hidden here, click Notepad to see the whole log ...`n")
    }
    [void]$fs.Seek($v.Pos, 'Begin')
    $buf = New-Object byte[] ($fs.Length - $v.Pos)
    $n = $fs.Read($buf, 0, $buf.Length); $v.Pos += $n
  } finally { $fs.Close() }
  $text = [Text.Encoding]::UTF8.GetString($buf, 0, $n).Replace([string][char]0xFEFF, '')
  $UI.LogBox.AppendText($AnsiCodes.Replace($text, ''))
  if ($UI.LogBox.Text.Length -gt 120000) { $UI.LogBox.Text = $UI.LogBox.Text.Substring($UI.LogBox.Text.Length - 80000) }
  if ($UI.LogFollow.IsChecked) { $UI.LogBox.ScrollToEnd() }
}

function Update-LogView {
  $v = $script:LogView; if (-not $v) { return }
  $c = $v.Cmd
  Read-NewLog
  $UI.LogEmpty.Visibility = if ($UI.LogBox.Text.Length) { 'Collapsed' } else { 'Visible' }
  $UI.LogEmpty.Text = if (Test-Path $v.Path) { 'Waiting for output…' } else { 'No log yet. Click Start to run this command.' }
  $s = Get-Status $c (Get-Listening)
  $UI.LogDot.Fill = B $StatusLook[$s][0]; $UI.LogStatus.Text = $StatusLook[$s][1]
  $meta = @()
  if ($c.group) { $meta += "group: $($c.group)" }
  $shKey = Get-ShellKey $c
  $meta += $(if ($script:Shells.Contains($shKey)) { $script:Shells[$shKey].Short } else { "$shKey (missing)" })
  if ($c.port) { $meta += "localhost:$($c.port)" }
  if ($Started[$c.name]) { $meta += "started $($Started[$c.name].ToString('h:mm tt'))" }
  if ($s -eq 'Failed') { $meta += "exit code $($Procs[$c.name].ExitCode)" }
  $UI.LogMeta.Text = if ($meta) { '·  ' + ($meta -join '  ·  ') } else { '' }
  $on = $s -in 'Running', 'Starting'
  $UI.LogToggleIcon.Text = if ($on) { [char]0xE71A } else { [char]0xE768 }
  $UI.LogToggleText.Text = if ($on) { 'Stop' } elseif ($s -in 'Done', 'Failed', 'Exited') { 'Run again' } else { 'Start' }
}

$UI.LogBack.Add_Click({ Hide-LogView })
$UI.LogToggle.Add_Click({ Invoke-Safe {
  $c = $script:LogView.Cmd
  if ((Get-Status $c (Get-Listening)) -in 'Running', 'Starting') { Stop-Cmd $c } else { Start-Cmd $c }
  Update-LogView } })
$UI.LogOpenUrl.Add_Click({ Invoke-Safe { $c = $script:LogView.Cmd; Start-Process $(if ($c.url) { $c.url } else { "http://localhost:$($c.port)" }) } })
$UI.LogClear.Add_Click({ $UI.LogBox.Clear(); $UI.LogEmpty.Visibility = 'Visible' })
$UI.LogNotepad.Add_Click({ Invoke-Safe { $p = $script:LogView.Path; if (Test-Path $p) { notepad $p } else { Show-Error 'No log yet. Start the command first.' } } })
$script:Main.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $script:LogView) { Hide-LogView } })
$logTimer = New-Object Windows.Threading.DispatcherTimer
$logTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$logTimer.Add_Tick({ try { Update-LogView } catch {} })   # started only while the log screen is open

$UI.AddBtn.Add_Click({ Invoke-Safe { Add-Command } })
$UI.StartAll.Add_Click({ Invoke-Safe {
  $errs = foreach ($c in $script:Commands) { try { Start-Cmd $c } catch { "$($c.name): $($_.Exception.Message)" } }
  Update-Status; if ($errs) { Show-Error ($errs -join "`n") }
} })
$UI.StopAll.Add_Click({ Invoke-Safe { foreach ($c in $script:Commands) { Stop-Cmd $c }; Update-Status } })
$UI.NavLogs.Add_Click({ Start-Process explorer.exe $LogDir })
$UI.NavConfig.Add_Click({ notepad $CfgPath })
$UI.Search.Add_TextChanged({ Apply-Filter })

Load-Commands
$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ try { Update-Status } catch {} })
$script:Built = $false
$script:Main.Add_ContentRendered({   # the window is on screen: now build the list
  if ($script:Built) { return }
  $script:Built = $true
  Build-Rows; $timer.Start()
  [GC]::Collect()
})
# Fast refresh while you use the window, slower when it is in the background
$script:Main.Add_Activated({ $timer.Interval = [TimeSpan]::FromSeconds(2); if ($script:Built) { try { Update-Status } catch {} } })
$script:Main.Add_Deactivated({ $timer.Interval = [TimeSpan]::FromSeconds(6) })
# Minimized: stop refreshing and give memory back to Windows
$script:Main.Add_StateChanged({
  if ($script:Main.WindowState -eq 'Minimized') {
    $timer.Stop(); $logTimer.Stop()
    Clear-Memory
  } elseif ($script:Built) {
    $timer.Start(); if ($script:LogView) { $logTimer.Start() }
    try { Update-Status } catch {}
  }
})
function Clear-Memory {
  [GC]::Collect(); [GC]::WaitForPendingFinalizers()
  try {
    if (-not ('LauncherMem' -as [type])) {   # loaded the first time only, while the window is minimized
      Add-Type -Name LauncherMem -Namespace '' -MemberDefinition '[DllImport("psapi.dll")] public static extern bool EmptyWorkingSet(IntPtr h);'
    }
    [void][LauncherMem]::EmptyWorkingSet([Diagnostics.Process]::GetCurrentProcess().Handle)
  } catch {}
}
[void]$script:Main.ShowDialog()
# Closing the window leaves running commands running; reopen to see or stop them.
