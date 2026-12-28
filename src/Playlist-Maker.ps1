<#
.SYNOPSIS
    Playlist Maker - Makes M3U playlists from your MP3s by decade, genre and artist, straight from their tags.

.DESCRIPTION
    PowerShell/WPF tool for making playlists from MP3 tags.

    It reads the ID3 tags of every MP3 in the music folders you add (artist, album artist,
    album, title, genre, year, track and length), then writes one .m3u8 (or .m3u) playlist per
    decade, genre, artist and decade-and-genre mix. It only ever writes playlists: the music
    files themselves are only read.

    Project layout (house style):
        <project>\Source\               the git repo (this script is in Source\src\)
        <project>\Source\assets\        icon (.ico) and logo (.png)
        <project>\Builds\               "Playlist Maker v<version>\" release folders, their zips and
                                        "Playlist Maker.lnk", made by Build.cmd (no exe)
    Settings and data: %APPDATA%\Playlist Maker

.NOTES
    Author:    Jason Rhodes
    Copyright: (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
    Version:   see $script:AppVersion below and CHANGELOG.md
    Runs in Windows PowerShell 5.1 on an STA thread (WPF needs it).
#>

#Requires -Version 5.1

$ErrorActionPreference = 'Stop'

# The version lives here and in CHANGELOG.md; Build.cmd stops if they disagree.
# Two-digit minor: 1.00, 1.01 ... 1.10. The release folder is "Playlist Maker v<version>".
$script:AppName     = 'Playlist Maker'
$script:AppVersion  = '1.12'
$script:Description = 'PowerShell/WPF tool for making playlists from MP3 tags'
$script:Copyright   = 'Copyright (c) 2026 Jason Rhodes'
$script:RepoUrl     = 'https://github.com/jason4bury/Playlist-Maker'
$script:IsPrivate   = $false   # public tool: settings and data in %APPDATA%\<App Name>
$script:AppId       = 'jason4bury.Playlist-Maker'   # taskbar ID; the shortcut made by New-PlaylistMakerShortcut.ps1 uses the same one

# ---------------------------------------------------------------------------
#  Where is everything? No exe: this script runs from Source\src\ (while
#  developing) or from a release folder, Builds\Playlist Maker v<version>\ (or
#  wherever the release zip was unpacked), with assets\ beside it.
# ---------------------------------------------------------------------------
# WPF needs an STA thread. Started any other way, restart in Windows PowerShell with -STA.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    return
}

# One taskbar button with the tool's own icon (not PowerShell's), and pinning it pins the tool.
try {
    Add-Type -Namespace 'HomeTool' -Name 'Shell' -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);'
    [void][HomeTool.Shell]::SetCurrentProcessExplicitAppUserModelID($script:AppId)
} catch { Write-Verbose "No taskbar ID: $($_.Exception.Message)" }

$script:ProgramDir = Split-Path -Parent $PSCommandPath
$script:AssetsDir  = @((Join-Path $script:ProgramDir 'assets'), (Join-Path (Split-Path -Parent $script:ProgramDir) 'assets')) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:AssetsDir) { $script:AssetsDir = Join-Path $script:ProgramDir 'assets' }

function Get-DataDir {
    <# Public tools: %APPDATA%\<App Name>. Private tools: <project>\Data, beside Source\ and
       Builds\, so nothing is written to the unencrypted drive. Never inside Source\ (keeps
       personal data out of git) or a release folder (each version has its own, so data kept
       there would be left behind by the next version). #>
    if (-not $script:IsPrivate) { return (Join-Path $env:APPDATA $script:AppName) }
    $up = Split-Path -Parent $script:ProgramDir
    # Source\src\<script> or Builds\<App> v<x.yy>\<script>: <project> is two levels up.
    if (@('Source', 'Builds') -contains (Split-Path -Leaf $up)) { return (Join-Path (Split-Path -Parent $up) 'Data') }
    return (Join-Path $script:ProgramDir 'Data')   # an unpacked release zip somewhere else
}
$script:DataDir      = Get-DataDir
$script:SettingsPath = Join-Path $script:DataDir 'settings.json'
$script:LogPath      = Join-Path $script:DataDir "$($script:AppName).log"
$script:CachePath    = Join-Path $script:DataDir 'tags.cache'     # tags read last time, so the next read is quick
$script:MadePath     = Join-Path $script:DataDir 'made.txt'       # the playlists this app has written
$script:KeptPath     = Join-Path $script:DataDir 'kept.txt'       # same-named playlists you chose to keep, made by something else
$script:ImportsPath  = Join-Path $script:DataDir 'imports.json'   # playlists you imported, as the songs they matched
$script:MinePath     = Join-Path $script:DataDir 'my-playlists.json'   # playlists you made yourself in New playlist...
$script:ServersPath  = Join-Path $script:DataDir 'servers.json'   # the playlists sent to each music server (their ids there)
if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, Microsoft.VisualBasic

# ---------------------------------------------------------------------------
#  Home Tools folder picker (shared helper, v1.00)
#
#  Windows' own Explorer-style "Select Folder" box (IFileOpenDialog with
#  FOS_PICKFOLDERS) in place of the old "Browse For Folder" tree.
#
#  HomeTools.FolderDialog has the same members as
#  System.Windows.Forms.FolderBrowserDialog, so a tool swaps
#      New-Object System.Windows.Forms.FolderBrowserDialog
#  for
#      New-Object HomeTools.FolderDialog
#  and keeps the rest of its code (Description, SelectedPath, ShowDialog,
#  Dispose, the "-eq 'OK'" checks).
#
#  - Description becomes the box's title; SelectedPath is where it opens
#    (or the nearest folder above it that still exists).
#  - ShowDialog() / ShowDialog($owner): $owner can be a WinForms form, a WPF
#    window, a window handle or nothing (then the active window owns it).
#  - Returns [System.Windows.Forms.DialogResult] OK / Cancel when WinForms is
#    loaded, or the text 'OK' / 'Cancel' when it isn't (compares the same).
#  - No generic collections, so it compiles in Windows PowerShell 5.1 and
#    PowerShell 7 alike.
#
#  Canonical copy: E:\Created\_shared\Folder-Picker\Folder-Picker.ps1.
#  Tools are single-file builds, so each tool carries its own copy of this block.
# ---------------------------------------------------------------------------
if (-not ('HomeTools.FolderDialog' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
namespace HomeTools {
    [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")] internal class FileOpenDialogCom { }
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IShellItem {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
        void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
        void Compare(IShellItem psi, uint hint, out int piOrder);
    }
    [ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IFileOpenDialog {
        [PreserveSig] int Show(IntPtr parent);
        void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
        void SetFileTypeIndex(uint iFileType);
        void GetFileTypeIndex(out uint piFileType);
        void Advise(IntPtr pfde, out uint pdwCookie);
        void Unadvise(uint dwCookie);
        void SetOptions(uint fos);
        void GetOptions(out uint pfos);
        void SetDefaultFolder(IShellItem psi);
        void SetFolder(IShellItem psi);
        void GetFolder(out IShellItem ppsi);
        void GetCurrentSelection(out IShellItem ppsi);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
        void GetResult(out IShellItem ppsi);
    }
    public class FolderDialog : IDisposable {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void SHCreateItemFromParsingName(string pszPath, IntPtr pbc, ref Guid riid, out IShellItem ppv);
        [DllImport("user32.dll")] private static extern IntPtr GetActiveWindow();

        public string Description = "";
        public string SelectedPath = "";
        public string InitialDirectory = "";
        public string OkButtonLabel = "";
        public bool ShowNewFolderButton = true;      // kept for FolderBrowserDialog code; the new box always has New folder
        public bool UseDescriptionForTitle = true;
        public bool AutoUpgradeEnabled = true;      // kept for FolderBrowserDialog code; always the new box
        public object RootFolder;                    // kept for FolderBrowserDialog code; not used
        public object Tag;

        public object ShowDialog() { return ShowDialog(null); }

        public object ShowDialog(object owner) {
            IFileOpenDialog dlg = (IFileOpenDialog)new FileOpenDialogCom();
            try {
                uint options;
                dlg.GetOptions(out options);
                dlg.SetOptions(options | 0x20 | 0x40 | 0x800);   // pick folders, file system only, must exist
                if (!string.IsNullOrEmpty(Description)) { dlg.SetTitle(Description.Replace("\r", " ").Replace("\n", " ")); }
                if (!string.IsNullOrEmpty(OkButtonLabel)) { dlg.SetOkButtonLabel(OkButtonLabel); }
                string start = NearestFolder(string.IsNullOrEmpty(SelectedPath) ? InitialDirectory : SelectedPath);
                if (start != null) {
                    try { Guid g = typeof(IShellItem).GUID; IShellItem item; SHCreateItemFromParsingName(start, IntPtr.Zero, ref g, out item); dlg.SetFolder(item); }
                    catch (Exception) { }
                }
                if (dlg.Show(OwnerHandle(owner)) != 0) { return Result("Cancel"); }
                IShellItem result;
                dlg.GetResult(out result);
                string path;
                result.GetDisplayName(0x80058000, out path);   // SIGDN_FILESYSPATH
                SelectedPath = path;
                return Result("OK");
            } finally { Marshal.ReleaseComObject(dlg); }
        }

        public void Reset() { Description = ""; SelectedPath = ""; InitialDirectory = ""; OkButtonLabel = ""; }
        public void Dispose() { }

        private static string NearestFolder(string path) {
            try {
                string p = string.IsNullOrEmpty(path) ? null : path.Trim().Trim('"');
                while (!string.IsNullOrEmpty(p)) {
                    if (Directory.Exists(p)) { return p; }
                    p = Path.GetDirectoryName(p);
                }
            } catch (Exception) { }
            return null;
        }

        private static IntPtr OwnerHandle(object owner) {
            try {
                if (owner is IntPtr) { return (IntPtr)owner; }
                if (owner != null) {
                    PropertyInfo h = owner.GetType().GetProperty("Handle");
                    if (h != null && h.PropertyType == typeof(IntPtr)) { return (IntPtr)h.GetValue(owner, null); }
                    Type helper = FindType("System.Windows.Interop.WindowInteropHelper");   // WPF window
                    if (helper != null) {
                        object w = Activator.CreateInstance(helper, new object[] { owner });
                        return (IntPtr)helper.GetProperty("Handle").GetValue(w, null);
                    }
                }
            } catch (Exception) { }
            return GetActiveWindow();
        }

        private static object Result(string name) {
            Type t = FindType("System.Windows.Forms.DialogResult");
            if (t != null) { return Enum.Parse(t, name); }
            return name;
        }

        private static Type FindType(string fullName) {
            foreach (Assembly a in AppDomain.CurrentDomain.GetAssemblies()) {
                Type t = a.GetType(fullName, false);
                if (t != null) { return t; }
            }
            return null;
        }
    }
}
'@
}


# ---------------------------------------------------------------------------
#  Small helpers
# ---------------------------------------------------------------------------
function Write-AppLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8 }
    catch { Write-Verbose "Couldn't write the log: $($_.Exception.Message)" }
}

function Get-AssetImage {
    <# A frozen BitmapImage for a WPF Image or window Icon, or $null if the asset is missing. #>
    param([string]$Name)
    $path = Join-Path $script:AssetsDir $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    if ($Name -like '*.ico') { return [Windows.Media.Imaging.BitmapFrame]::Create((New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))), 'None', 'OnLoad') }   # every size of the .ico, so the taskbar and title bar get a sharp, full-size icon
    $img = New-Object Windows.Media.Imaging.BitmapImage
    $img.BeginInit()
    $img.StreamSource = New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))
    $img.CacheOption  = 'OnLoad'
    $img.EndInit(); $img.Freeze()
    return $img
}

# Genre groups to start with: one per line, "Name = genre, genre, ...". Edit them with Edit groups...
$script:DefaultGroups = @(
    'Dance floor = Dance, Disco, House, Trance, Techno, Eurodance, Euro-House, Club, Club-House, Acid House, Progressive Trance, Drum & Bass, Rave'
    'Chill = Chillout, Chill-out, Ambient, New Age, Easy Listening, Trip-Hop, Downtempo, Lounge, Instrumental, Acoustic'
    'All Rock = Rock, Classic Rock, Hard Rock, Soft Rock, Progressive Rock, Gothic Rock, Southern Rock, Alternative Rock, Indie Rock, Glam Rock, Punk, Punk Rock, Metal, Heavy Metal, Rock & Roll, Rockabilly, Folk/Rock, Folk-Rock'
    'Soul & Funk = Soul, Northern Soul, R&B, Funk, Gospel, Motown, Jazz+Funk, Pop/Funk'
    'Jazz & Swing = Jazz, Big Band, Swing, Acid Jazz, Fusion, Bebop, Jive'
    'Ballads = Ballad, Power Ballad'
) -join "`n"

function Get-AppSetting {
    <# Settings from settings.json in the data folder, with the defaults for anything unset. #>
    $s = [ordered]@{
        Look = 'Light'; Folders = @()
        Decades = $true; Genres = $true; Artists = $true; Mixes = $true; Groups = $true; Shuffles = $true; MinSongs = 5
        GroupText = $script:DefaultGroups; SkipGenres = 'Spoken Word, Speech, Comedy, Trailer, Audiobook, Podcast'; ShuffleSizes = '10, 15, 25, 50, 100, 250'
        Order = 'Artist'; ArtistFrom = 'Artist'; Paths = 'Relative'; FileType = '.m3u8'
        SaveTo = 'One'; SubFolder = 'Playlists'; OneFolder = ''
        # Music servers (Set up... under Music servers). Keys and tokens are kept encrypted for this Windows user.
        ServerKinds = 'Decade, Genre, Mix, Group, Imported, Mine'
        GonicOn = $false; GonicFolder = ''; GonicUser = '1'; GonicPaths = ''
        SubsonicOn = $false; SubsonicFolder = ''; SubsonicPaths = ''
        JellyOn = $false; JellyUrl = ''; JellyKey = ''; JellyUser = ''; JellyPaths = ''
        PlexOn = $false; PlexUrl = ''; PlexToken = ''; PlexLibrary = ''; PlexPaths = ''
    }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $j = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if (-not $s.Contains($p.Name)) { continue }
                $s[$p.Name] = switch ($p.Name) {
                    'Folders'  { @($p.Value | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
                    'MinSongs' { [int]$p.Value }
                    { $_ -in 'Decades', 'Genres', 'Artists', 'Mixes', 'Groups', 'Shuffles', 'GonicOn', 'SubsonicOn', 'JellyOn', 'PlexOn' } { [bool]$p.Value }
                    default    { [string]$p.Value }
                }
            }
        } catch { Write-AppLog "settings.json couldn't be read: $($_.Exception.Message)" }
    }
    return $s
}

function Save-AppSetting {
    try { [pscustomobject]$script:Settings | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8 }
    catch { Write-AppLog "settings.json couldn't be saved: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------------------
#  Look: Light, Dark or System (follow Windows). Used from the next start.
# ---------------------------------------------------------------------------
$script:Settings = Get-AppSetting
function Test-DarkLook {
    switch ($script:Settings.Look) {
        'Dark' { return $true }
        'System' {
            try { return ([int](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0) }
            catch { return $false }  # deliberate: the Windows light/dark setting cannot be read, so the light look
        }
        default { return $false }
    }
}
$script:Dark = Test-DarkLook
$script:Palette = if ($script:Dark) {
    @{ Page = '#141A1B'; Card = '#1C2426'; Line = '#2F3B3E'; ScrollThumb = '#2F3B3E'; Ink = '#E6EEEE'; Soft = '#9AAAAD'; Accent = '#0F8F80'; AccentInk = '#FFFFFF'
       Field = '#121718'; Hover = '#243032'; Select = '#1E4A46'; Good = '#4CC38A'; Warn = '#E0A040'; Bad = '#F07178' }
} else {
    @{ Page = '#F3F7F7'; Card = '#FFFFFF'; Line = '#D6E0E0'; ScrollThumb = '#7E8B8C'; Ink = '#1C2728'; Soft = '#586668'; Accent = '#0F7A6E'; AccentInk = '#FFFFFF'
       Field = '#FFFFFF'; Hover = '#E9F3F2'; Select = '#D3ECE8'; Good = '#1E8A57'; Warn = '#9A5B00'; Bad = '#B3261E' }
}
$script:BrushConv = New-Object Windows.Media.BrushConverter
function Get-Brush([string]$Key) { return $script:BrushConv.ConvertFromString($script:Palette[$Key]) }

function Set-TitleBar([Windows.Window]$Window) {
    <# A dark title bar in the dark look (Windows 10 20H1 and later; older Windows ignores it). #>
    if (-not $script:Dark) { return }
    try {
        if (-not ('PmDwm' -as [type])) { Add-Type -Namespace '' -Name 'PmDwm' -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);' }
        $h = (New-Object Windows.Interop.WindowInteropHelper $Window).EnsureHandle()
        $on = 1; [void][PmDwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4)
    } catch { Write-Verbose 'no dark title bar' }
}

function Expand-Xaml([string]$Xaml) {
    <# Puts the look's colours into a window's XAML ({Page}, {Ink} ...). #>
    foreach ($k in $script:Palette.Keys) { $Xaml = $Xaml.Replace("{$k}", $script:Palette[$k]) }
    return $Xaml
}

function New-XamlWindow {
    param([Parameter(Mandatory)][string]$Xaml, [Windows.Window]$Owner)
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](Expand-Xaml $Xaml))))
    if ($Owner) { $w.Owner = $Owner; $w.Icon = $Owner.Icon }
    $w.Add_SourceInitialized({ Set-TitleBar $this })
    return $w
}

# Shared styles: rounded buttons (normal and accent), slim scroll bars, text boxes, tick boxes,
# drop-down lists, list rows and the pill buttons that filter the list.
$script:Styles = @'
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="Padding" Value="14,6"/><Setter Property="Margin" Value="0,0,8,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Select}"/><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="{Accent}"/><Setter Property="Foreground" Value="{AccentInk}"/><Setter Property="BorderBrush" Value="{Accent}"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderThickness="0" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Opacity" Value="0.7"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuThumb" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Border x:Name="T" CornerRadius="4" Background="{ScrollThumb}"/>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="{Soft}"/></Trigger>
          <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/><Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Vertical">
          <Setter Property="Width" Value="12"/><Setter Property="MinWidth" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Width="6" HorizontalAlignment="Center" Margin="0,3">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Width" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Height" Value="12"/><Setter Property="MinHeight" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" Height="6" VerticalAlignment="Center" Margin="3,0">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageLeftCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageRightCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Height" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,8,0,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Box" Width="18" Height="18" CornerRadius="4" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" VerticalAlignment="Center">
            <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="{AccentInk}" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{Accent}"/><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="Tick" Property="Visibility" Value="Visible"/>
          </Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="ComboToggle" TargetType="ToggleButton">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Border x:Name="B" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6">
          <TextBlock Text="&#xE70D;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="{Soft}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Height" Value="32"/><Setter Property="Cursor" Value="Hand"/><Setter Property="Margin" Value="0,4,0,0"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox">
        <Grid>
          <ToggleButton Style="{StaticResource ComboToggle}" Focusable="False" ClickMode="Press"
                        IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"/>
          <ContentPresenter Content="{TemplateBinding SelectionBoxItem}" Margin="10,0,32,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
            <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,4,0,0"
                    MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
              <ScrollViewer MaxHeight="360" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer>
            </Border>
          </Popup>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="4"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListBoxItem">
      <Setter Property="Padding" Value="0"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,6" CornerRadius="6"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Pill" TargetType="RadioButton">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,0,6,6"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <Border x:Name="B" Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="15" Padding="13,5"><ContentPresenter VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Accent}"/><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/>
            <Setter Property="Foreground" Value="{AccentInk}"/>
          </Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Head" TargetType="TextBlock">
      <Setter Property="FontSize" Value="14"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Margin" Value="0,18,0,2"/>
    </Style>
    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="Margin" Value="0,10,0,0"/>
    </Style>
'@

#region MESSAGES
# ---------------------------------------------------------------------------
#  Messages and questions in the app's own look (not Windows' grey MessageBox)
# ---------------------------------------------------------------------------
$script:MessageXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="480" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22,18,22,16">
    <TextBlock x:Name="MsgText" TextWrapping="Wrap" LineHeight="20"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="MsgYes" Style="{StaticResource Accent}" MinWidth="80" IsDefault="True"/>
      <Button x:Name="MsgNo" MinWidth="80" Margin="0" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@.Replace('STYLES', $script:Styles)

function Show-AppMessage {
    <# A message, or a question (with -NoText: $true for the first button). #>
    param([Parameter(Mandatory)][string]$Text, [string]$Title = $script:AppName, [string]$YesText = 'OK', [string]$NoText,
          [Windows.Window]$Owner = $script:Window)
    $w = New-XamlWindow $script:MessageXaml $Owner
    $w.Title = $Title
    $w.FindName('MsgText').Text = $Text
    $yes = $w.FindName('MsgYes'); $no = $w.FindName('MsgNo')
    $yes.Content = $YesText
    if ($NoText) { $no.Content = $NoText } else { $no.Visibility = 'Collapsed'; $yes.Margin = '0'; $yes.IsCancel = $true }
    $script:MsgAnswer = $false
    $yes.Add_Click({ $script:MsgAnswer = $true; $w.Close() })
    $no.Add_Click({ $w.Close() })
    [void]$w.ShowDialog()
    return $script:MsgAnswer
}
#endregion MESSAGES

#region ABOUT-BOX
# ---------------------------------------------------------------------------
#  About box (house style): logo, name, version, the one-line description,
#  the copyright and MIT licence, the repo link and where settings live.
# ---------------------------------------------------------------------------
$script:AboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="WidthAndHeight" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22" MaxWidth="440">
    <StackPanel Orientation="Horizontal">
      <Image x:Name="AboutLogo" Width="64" Height="64" Margin="0,0,16,0" RenderOptions.BitmapScalingMode="HighQuality"/>
      <StackPanel VerticalAlignment="Center">
        <TextBlock x:Name="AboutName" FontSize="20" FontWeight="SemiBold"/>
        <TextBlock x:Name="AboutVersion" Foreground="{Soft}"/>
      </StackPanel>
    </StackPanel>
    <TextBlock x:Name="AboutDescription" TextWrapping="Wrap" Margin="0,14,0,0"/>
    <TextBlock x:Name="AboutData" TextWrapping="Wrap" Margin="0,10,0,0" Foreground="{Soft}"/>
    <TextBlock Margin="0,10,0,0"><Hyperlink x:Name="AboutRepo" Foreground="{Accent}"><Run x:Name="AboutRepoText"/></Hyperlink></TextBlock>
    <TextBlock x:Name="AboutCopyright" Margin="0,4,0,0" Foreground="{Soft}"/>
    <Button x:Name="AboutClose" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,16,0,0" IsDefault="True" IsCancel="True"/>
  </StackPanel>
</Window>
'@.Replace('STYLES', $script:Styles)

function Show-About {
    param([Windows.Window]$Owner)
    $w = New-XamlWindow $script:AboutXaml $Owner
    $w.Title = "About $script:AppName"
    $w.FindName('AboutLogo').Source       = Get-AssetImage 'Playlist-Maker.png'
    $w.FindName('AboutName').Text         = $script:AppName
    $w.FindName('AboutVersion').Text      = "Version $script:AppVersion"
    $w.FindName('AboutDescription').Text  = $script:Description
    $w.FindName('AboutData').Text         = "Settings and data: $script:DataDir"
    $w.FindName('AboutRepoText').Text     = $script:RepoUrl
    $w.FindName('AboutRepo').NavigateUri  = [Uri]$script:RepoUrl
    $w.FindName('AboutRepo').Add_RequestNavigate({ param($s, $e) Start-Process $e.Uri.AbsoluteUri; $e.Handled = $true })
    $w.FindName('AboutCopyright').Text    = "$script:Copyright  ·  MIT licence"
    $w.FindName('AboutClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}
#endregion ABOUT-BOX

#region TAGS
# ---------------------------------------------------------------------------
#  Reading the tags (C#, on background threads, so the window stays usable),
#  grouping the songs into playlists and writing them. Tags are read straight
#  from the files: ID3v2.2, 2.3 and 2.4 at the start, ID3v1 at the end. The
#  length comes from the first MPEG frame (Xing/Info/VBRI header for VBR files).
# ---------------------------------------------------------------------------
if (-not ('PmScan' -as [type])) {
    Add-Type -ReferencedAssemblies System.Xml -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

public static class PmText {
    public static string Clock(long s) {
        if (s <= 0) return "";
        return s >= 3600 ? string.Format("{0}:{1:00}:{2:00}", s / 3600, s / 60 % 60, s % 60) : string.Format("{0}:{1:00}", s / 60, s % 60);
    }
    public static string Long(long s) {
        if (s <= 0) return "length unknown";
        long m = (s + 30) / 60;
        if (m < 60) return m + " min";
        return (m / 60) + " h" + (m % 60 > 0 ? " " + (m % 60) + " min" : "");
    }
}

public class PmSong {
    public string Path { get; set; }
    public string Root { get; set; }
    public string Artist { get; set; }
    public string AlbumArtist { get; set; }
    public string Album { get; set; }
    public string Title { get; set; }
    public string Genre { get; set; }      // several genres are kept as "Rock;Pop"
    public int Year { get; set; }
    public int Track { get; set; }
    public int Disc { get; set; }
    public int Seconds { get; set; }
    public long Size { get; set; }
    public long Ticks { get; set; }
    internal string SortArtist = "";      // the artist as sorted, worked out once per build
    public PmSong() { Path = ""; Root = ""; Artist = ""; AlbumArtist = ""; Album = ""; Title = ""; Genre = ""; }
    public string ShownTitle { get { return Title.Length > 0 ? Title : System.IO.Path.GetFileNameWithoutExtension(Path); } }
    public string Line { get { return Artist.Length > 0 ? Artist + " - " + ShownTitle : ShownTitle; } }
    public string Info {
        get {
            var parts = new List<string>();
            if (Album.Length > 0) parts.Add(Album);
            parts.Add(Year > 0 ? Year.ToString() : "no year");
            parts.Add(Genre.Length > 0 ? Genre.Replace(";", ", ") : "no genre");
            if (Seconds > 0) parts.Add(PmText.Clock(Seconds));
            return string.Join("  \u00B7  ", parts.ToArray());
        }
    }
}

public static class PmTags {
    static readonly Encoding Latin1 = Encoding.GetEncoding(28591);
    // ID3v1 genre numbers (with the Winamp additions), used by "(17)" style ID3v2 genres too.
    static readonly string[] Genres = {
        "Blues","Classic Rock","Country","Dance","Disco","Funk","Grunge","Hip-Hop","Jazz","Metal","New Age","Oldies","Other","Pop","R&B","Rap",
        "Reggae","Rock","Techno","Industrial","Alternative","Ska","Death Metal","Pranks","Soundtrack","Euro-Techno","Ambient","Trip-Hop","Vocal",
        "Jazz+Funk","Fusion","Trance","Classical","Instrumental","Acid","House","Game","Sound Clip","Gospel","Noise","Alternative Rock","Bass",
        "Soul","Punk","Space","Meditative","Instrumental Pop","Instrumental Rock","Ethnic","Gothic","Darkwave","Techno-Industrial","Electronic",
        "Pop-Folk","Eurodance","Dream","Southern Rock","Comedy","Cult","Gangsta","Top 40","Christian Rap","Pop/Funk","Jungle","Native American",
        "Cabaret","New Wave","Psychedelic","Rave","Showtunes","Trailer","Lo-Fi","Tribal","Acid Punk","Acid Jazz","Polka","Retro","Musical",
        "Rock & Roll","Hard Rock","Folk","Folk-Rock","National Folk","Swing","Fast Fusion","Bebop","Latin","Revival","Celtic","Bluegrass",
        "Avantgarde","Gothic Rock","Progressive Rock","Psychedelic Rock","Symphonic Rock","Slow Rock","Big Band","Chorus","Easy Listening",
        "Acoustic","Humour","Speech","Chanson","Opera","Chamber Music","Sonata","Symphony","Booty Bass","Primus","Porn Groove","Satire",
        "Slow Jam","Club","Tango","Samba","Folklore","Ballad","Power Ballad","Rhythmic Soul","Freestyle","Duet","Punk Rock","Drum Solo",
        "A Cappella","Euro-House","Dance Hall","Goa","Drum & Bass","Club-House","Hardcore","Terror","Indie","BritPop","Negerpunk","Polsk Punk",
        "Beat","Christian Gangsta Rap","Heavy Metal","Black Metal","Crossover","Contemporary Christian","Christian Rock","Merengue","Salsa",
        "Thrash Metal","Anime","JPop","Synthpop","Abstract","Art Rock","Baroque","Bhangra","Big Beat","Breakbeat","Chillout","Downtempo","Dub",
        "EBM","Eclectic","Electro","Electroclash","Emo","Experimental","Garage","Global","IDM","Illbient","Industro-Goth","Jam Band","Krautrock",
        "Leftfield","Lounge","Math Rock","New Romantic","Nu-Breakz","Post-Punk","Post-Rock","Psytrance","Shoegaze","Space Rock","Trop Rock",
        "World Music","Neoclassical","Audiobook","Audio Theatre","Neue Deutsche Welle","Podcast","Indie Rock","G-Funk","Dubstep","Garage Rock","Psybient"
    };

    static int ReadFull(Stream s, byte[] b, int n) {
        int got = 0;
        while (got < n) { int r = s.Read(b, got, n - got); if (r <= 0) break; got += r; }
        return got;
    }
    static int Syncsafe(byte[] b, int o) { return (b[o] & 0x7F) << 21 | (b[o + 1] & 0x7F) << 14 | (b[o + 2] & 0x7F) << 7 | (b[o + 3] & 0x7F); }
    static int BE32(byte[] b, int o) { return b[o] << 24 | b[o + 1] << 16 | b[o + 2] << 8 | b[o + 3]; }
    static byte[] Unsync(byte[] d) {
        var o = new List<byte>(d.Length);
        for (int i = 0; i < d.Length; i++) { o.Add(d[i]); if (d[i] == 0xFF && i + 1 < d.Length && d[i + 1] == 0) i++; }
        return o.ToArray();
    }
    static string Clean(string s) { return s.Replace("\uFEFF", "").Trim('\0', ' ', '\t', '\r', '\n'); }

    // A text frame's values (ID3v2.4 can hold several, separated by NULs).
    static List<string> Text(byte[] d, int off) {
        var vals = new List<string>();
        if (off >= d.Length) return vals;
        int enc = d[off];
        int n = d.Length - off - 1;
        string t;
        switch (enc) {
            case 1:
                if (n >= 2 && d[off + 1] == 0xFE && d[off + 2] == 0xFF) t = Encoding.BigEndianUnicode.GetString(d, off + 3, n - 2);
                else if (n >= 2 && d[off + 1] == 0xFF && d[off + 2] == 0xFE) t = Encoding.Unicode.GetString(d, off + 3, n - 2);
                else t = Encoding.Unicode.GetString(d, off + 1, n);
                t = t.Replace("\uFFFE", "");
                break;
            case 2: t = Encoding.BigEndianUnicode.GetString(d, off + 1, n); break;
            case 3: t = Encoding.UTF8.GetString(d, off + 1, n); break;
            default: t = Latin1.GetString(d, off + 1, n); break;
        }
        foreach (var p in t.Split('\0')) { var c = Clean(p); if (c.Length > 0) vals.Add(c); }
        return vals;
    }

    static string Map(string id) {
        switch (id) {
            case "TPE1": case "TP1": return "artist";
            case "TPE2": case "TP2": return "albumartist";
            case "TALB": case "TAL": return "album";
            case "TIT2": case "TT2": return "title";
            case "TCON": case "TCO": return "genre";
            case "TYER": case "TYE": case "TDRC": return "year";
            case "TORY": case "TOR": case "TDOR": return "orig";
            case "TRCK": case "TRK": return "track";
            case "TPOS": case "TPA": return "disc";
            case "TLEN": case "TLE": return "tlen";
        }
        return null;
    }

    public static int FirstNumber(string s, int digits) {
        var m = Regex.Match(s ?? "", digits == 4 ? @"\d{4}" : @"\d+");
        int v; return m.Success && int.TryParse(m.Value.Length > 6 ? m.Value.Substring(0, 6) : m.Value, out v) ? v : 0;
    }

    // "(17)", "(17)Rock", "17", "Rock" and "Rock;Pop" all become plain names.
    public static string Genre(IEnumerable<string> raw) {
        var outp = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        Action<string> add = g => { g = g.Trim(); if (g.Length > 0 && seen.Add(g)) outp.Add(g); };
        foreach (var r0 in raw) {
            foreach (var part in r0.Split(';')) {
                string r = part.Trim();
                var refs = new List<string>();
                while (r.StartsWith("(") && !r.StartsWith("((")) {
                    int close = r.IndexOf(')');
                    if (close < 0) break;
                    string inner = r.Substring(1, close - 1);
                    int n;
                    if (int.TryParse(inner, out n)) { if (n >= 0 && n < Genres.Length) refs.Add(Genres[n]); }
                    else if (inner == "RX") refs.Add("Remix");
                    else if (inner == "CR") refs.Add("Cover");
                    r = r.Substring(close + 1).Trim();
                }
                if (r.StartsWith("((")) r = r.Substring(1);
                int num;
                if (r.Length > 0 && int.TryParse(r, out num)) { r = num >= 0 && num < Genres.Length ? Genres[num] : ""; }
                if (r.Length > 0) add(r); else foreach (var g in refs) add(g);
            }
        }
        return string.Join(";", outp.ToArray());
    }

    public static PmSong Read(string path) {
        var s = new PmSong { Path = path };
        var v = new Dictionary<string, List<string>>();
        long audioStart = 0;
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 4096)) {
            long len = fs.Length, audioEnd = len;
            byte[] h = new byte[10];
            if (ReadFull(fs, h, 10) == 10 && h[0] == 'I' && h[1] == 'D' && h[2] == '3' && h[3] >= 2 && h[3] <= 4) {
                int ver = h[3], flags = h[5], size = Syncsafe(h, 6);
                audioStart = 10 + size + ((flags & 0x10) != 0 ? 10 : 0);
                long end = Math.Min(len, 10 + (long)size);
                Stream st = fs;
                if ((flags & 0x80) != 0 && ver < 4) {
                    // The whole tag is "unsynchronised": undo it in memory first.
                    byte[] all = new byte[end - 10];
                    ReadFull(fs, all, all.Length);
                    all = Unsync(all);
                    st = new MemoryStream(all);
                    end = all.Length;
                }
                if ((flags & 0x40) != 0 && ver >= 3) {   // extended header
                    byte[] e = new byte[4];
                    ReadFull(st, e, 4);
                    int es = ver == 4 ? Syncsafe(e, 0) - 4 : BE32(e, 0);
                    if (es > 0) st.Seek(es, SeekOrigin.Current);
                }
                Frames(st, end, ver, v);
            }
            // ID3v1 at the end fills in anything the ID3v2 tag hasn't got.
            if (len >= 128) {
                byte[] t = new byte[128];
                fs.Seek(len - 128, SeekOrigin.Begin);
                if (ReadFull(fs, t, 128) == 128 && t[0] == 'T' && t[1] == 'A' && t[2] == 'G') {
                    audioEnd = len - 128;
                    Fill(v, "title", Clean(Latin1.GetString(t, 3, 30)));
                    Fill(v, "artist", Clean(Latin1.GetString(t, 33, 30)));
                    Fill(v, "album", Clean(Latin1.GetString(t, 63, 30)));
                    Fill(v, "year", Clean(Latin1.GetString(t, 93, 4)));
                    if (t[125] == 0 && t[126] != 0) Fill(v, "track", t[126].ToString());
                    if (t[127] < Genres.Length) Fill(v, "genre", Genres[t[127]]);
                }
            }
            s.Seconds = Length(fs, audioStart, audioEnd);
        }
        s.Artist = First(v, "artist");
        s.AlbumArtist = First(v, "albumartist");
        s.Album = First(v, "album");
        s.Title = First(v, "title");
        s.Genre = v.ContainsKey("genre") ? Genre(v["genre"]) : "";
        int orig = FirstNumber(First(v, "orig"), 4), year = FirstNumber(First(v, "year"), 4);
        s.Year = orig >= 1000 ? orig : year;      // the original year beats a reissue's year
        s.Track = FirstNumber(First(v, "track"), 0);
        s.Disc = FirstNumber(First(v, "disc"), 0);
        if (s.Seconds <= 0) { int ms = FirstNumber(First(v, "tlen"), 0); if (ms > 0) s.Seconds = (ms + 500) / 1000; }
        return s;
    }

    static string First(Dictionary<string, List<string>> v, string k) { List<string> l; return v.TryGetValue(k, out l) && l.Count > 0 ? l[0] : ""; }
    static void Fill(Dictionary<string, List<string>> v, string k, string val) {
        if (val.Length == 0 || (v.ContainsKey(k) && v[k].Count > 0)) return;
        v[k] = new List<string> { val };
    }

    static void Frames(Stream st, long end, int ver, Dictionary<string, List<string>> v) {
        int hdr = ver == 2 ? 6 : 10;
        byte[] fh = new byte[10];
        while (st.Position + hdr <= end) {
            if (ReadFull(st, fh, hdr) < hdr || fh[0] == 0) break;      // padding
            int idLen = ver == 2 ? 3 : 4;
            for (int i = 0; i < idLen; i++) { byte c = fh[i]; if (!((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))) return; }
            string id = Encoding.ASCII.GetString(fh, 0, idLen);
            int size, fl = 0;
            if (ver == 2) size = fh[3] << 16 | fh[4] << 8 | fh[5];
            else {
                // Some programs wrote ID3v2.4 sizes the v2.3 way: a set top bit gives them away.
                bool plain = ver == 3 || ((fh[4] | fh[5] | fh[6] | fh[7]) & 0x80) != 0;
                size = plain ? BE32(fh, 4) : Syncsafe(fh, 4);
                fl = fh[8] << 8 | fh[9];
            }
            if (size <= 0 || st.Position + size > end) break;
            string key = Map(id);
            if (key == null || size > 1 << 20) { st.Seek(size, SeekOrigin.Current); continue; }
            byte[] d = new byte[size];
            if (ReadFull(st, d, size) < size) break;
            int off = 0;
            if (ver == 3) { if ((fl & 0x00C0) != 0) continue; if ((fl & 0x0020) != 0) off += 1; }
            if (ver == 4) {
                if ((fl & 0x000C) != 0) continue;            // compressed or encrypted
                if ((fl & 0x0002) != 0) d = Unsync(d);
                if ((fl & 0x0040) != 0) off += 1;            // group id
                if ((fl & 0x0001) != 0) off += 4;            // data length
            }
            var vals = Text(d, off);
            if (vals.Count == 0) continue;
            if (!v.ContainsKey(key) || key == "genre") {
                List<string> l;
                if (!v.TryGetValue(key, out l)) { l = new List<string>(); v[key] = l; }
                l.AddRange(vals);
            }
        }
    }

    static readonly int[] Br1 = { 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 };
    static readonly int[] Br2 = { 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 };
    static readonly int[] Sr1 = { 44100, 48000, 32000 };

    // The song's length in seconds from the first MPEG audio frame.
    static int Length(FileStream fs, long start, long audioEnd) {
        if (start >= audioEnd) start = 0;
        byte[] b = new byte[65536];
        fs.Seek(start, SeekOrigin.Begin);
        int n = ReadFull(fs, b, b.Length);
        for (int i = 0; i + 4 < n; i++) {
            if (b[i] != 0xFF || (b[i + 1] & 0xE0) != 0xE0) continue;
            int ver = (b[i + 1] >> 3) & 3, layer = (b[i + 1] >> 1) & 3, bri = b[i + 2] >> 4, sri = (b[i + 2] >> 2) & 3, pad = (b[i + 2] >> 1) & 1;
            if (ver == 1 || layer != 1 || bri == 0 || bri == 15 || sri == 3) continue;    // Layer III only
            bool m1 = ver == 3;
            int br = (m1 ? Br1 : Br2)[bri], sr = Sr1[sri] / (m1 ? 1 : ver == 2 ? 2 : 4);
            int flen = (m1 ? 144000 : 72000) * br / sr + pad;
            if (i + flen + 1 < n && (b[i + flen] != 0xFF || (b[i + flen + 1] & 0xE0) != 0xE0)) continue;   // not followed by another frame
            bool mono = (b[i + 3] >> 6) == 3;
            int side = m1 ? (mono ? 17 : 32) : (mono ? 9 : 17);
            int spf = m1 ? 1152 : 576;
            long frames = 0;
            int x = i + 4 + side;
            if (x + 12 < n && ((b[x] == 'X' && b[x + 1] == 'i' && b[x + 2] == 'n' && b[x + 3] == 'g') || (b[x] == 'I' && b[x + 1] == 'n' && b[x + 2] == 'f' && b[x + 3] == 'o'))) {
                if ((BE32(b, x + 4) & 1) != 0) frames = (uint)BE32(b, x + 8);
            } else {
                int vb = i + 36;
                if (vb + 18 < n && b[vb] == 'V' && b[vb + 1] == 'B' && b[vb + 2] == 'R' && b[vb + 3] == 'I') frames = (uint)BE32(b, vb + 14);
            }
            if (frames > 0) return (int)Math.Round(frames * (double)spf / sr);
            long bytes = audioEnd - (start + i);
            return bytes > 0 ? (int)Math.Round(bytes * 8.0 / (br * 1000.0)) : 0;
        }
        return 0;
    }
}

// Finds the MP3s and reads them, four at a time, using the cache for files that haven't changed.
public static class PmScan {
    public static volatile bool Busy, Cancel;
    public static volatile string Phase = "", Now = "", Failure;
    public static int Found, Done, FromCache, Failed;
    public static List<PmSong> Songs;
    public static List<string> Problems = new List<string>();

    public static void Start(string[] roots, string cachePath) {
        Busy = true; Cancel = false; Phase = "Finding"; Now = ""; Failure = null; Found = 0; Done = 0; FromCache = 0; Failed = 0;
        Songs = null; Problems = new List<string>();
        Task.Run(() => {
            try { Run(roots, cachePath); }
            catch (Exception e) { Failure = e.Message; }
            finally { Busy = false; }
        });
    }

    static void Note(string what) { lock (Problems) { if (Problems.Count < 200) Problems.Add(what); } }

    static void Walk(string dir, string root, List<string[]> files) {
        if (Cancel) return;
        Now = dir;
        try {
            foreach (var f in Directory.EnumerateFiles(dir, "*.mp3"))
                if (string.Equals(System.IO.Path.GetExtension(f), ".mp3", StringComparison.OrdinalIgnoreCase)) { files.Add(new[] { root, f }); Found++; }
        } catch (Exception e) { Note(dir + "  (" + e.Message + ")"); }
        string[] subs;
        try { subs = Directory.GetDirectories(dir); } catch (Exception) { return; }
        foreach (var d in subs) {
            try {
                var a = File.GetAttributes(d);
                if ((a & FileAttributes.ReparsePoint) != 0) continue;                                     // links and junctions
                if ((a & FileAttributes.Hidden) != 0 && (a & FileAttributes.System) != 0) continue;     // Recycle Bin and the like
            } catch (Exception) { continue; }
            Walk(d, root, files);
        }
    }

    static void Run(string[] roots, string cachePath) {
        var cache = Load(cachePath);
        var files = new List<string[]>();
        foreach (var r in roots) {
            if (!Directory.Exists(r)) { Note(r + "  (folder not found)"); continue; }
            Walk(r, r, files);
        }
        if (Cancel) return;
        Phase = "Reading";
        var result = new PmSong[files.Count];
        Parallel.For(0, files.Count, new ParallelOptions { MaxDegreeOfParallelism = 4 }, (i, state) => {
            if (Cancel) { state.Stop(); return; }
            string root = files[i][0], p = files[i][1];
            Now = p;
            try {
                var fi = new FileInfo(p);
                long size = fi.Length, ticks = fi.LastWriteTimeUtc.Ticks;
                PmSong c;
                if (cache.TryGetValue(p, out c) && c.Size == size && c.Ticks == ticks) { Interlocked.Increment(ref FromCache); }
                else { c = PmTags.Read(p); c.Size = size; c.Ticks = ticks; }
                c.Root = root;
                result[i] = c;
            } catch (Exception e) { Interlocked.Increment(ref Failed); Note(p + "  (" + e.Message + ")"); }
            Interlocked.Increment(ref Done);
        });
        if (Cancel) return;
        var list = new List<PmSong>();
        foreach (var s in result) if (s != null) list.Add(s);
        // Keep what's cached for folders that weren't read this time, so adding one back is quick.
        var keep = new List<PmSong>(list);
        var here = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var s in list) here.Add(s.Path);
        foreach (var kv in cache) {
            bool under = false;
            foreach (var r in roots) if (kv.Key.StartsWith(r.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase)) { under = true; break; }
            if (!under && !here.Contains(kv.Key)) keep.Add(kv.Value);
        }
        try { Save(cachePath, keep); } catch (Exception e) { Note("The tag cache couldn't be saved  (" + e.Message + ")"); }
        Songs = list;
    }

    static string F(string s) { return (s ?? "").Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' '); }

    static Dictionary<string, PmSong> Load(string path) {
        var d = new Dictionary<string, PmSong>(StringComparer.OrdinalIgnoreCase);
        if (!File.Exists(path)) return d;
        try {
            using (var r = new StreamReader(path, Encoding.UTF8)) {
                if (r.ReadLine() != "PM1") return d;
                string line;
                while ((line = r.ReadLine()) != null) {
                    var f = line.Split('\t');
                    if (f.Length < 12) continue;
                    var s = new PmSong { Path = f[0], Size = long.Parse(f[1]), Ticks = long.Parse(f[2]), Artist = f[3], AlbumArtist = f[4], Album = f[5],
                                         Title = f[6], Genre = f[7], Year = int.Parse(f[8]), Track = int.Parse(f[9]), Disc = int.Parse(f[10]), Seconds = int.Parse(f[11]) };
                    d[s.Path] = s;
                }
            }
        } catch (Exception) { d.Clear(); }
        return d;
    }

    static void Save(string path, List<PmSong> songs) {
        string tmp = path + ".new";
        using (var w = new StreamWriter(tmp, false, new UTF8Encoding(false))) {
            w.WriteLine("PM1");
            foreach (var s in songs)
                w.WriteLine(string.Join("\t", new[] { F(s.Path), s.Size.ToString(), s.Ticks.ToString(), F(s.Artist), F(s.AlbumArtist), F(s.Album), F(s.Title),
                                                      F(s.Genre), s.Year.ToString(), s.Track.ToString(), s.Disc.ToString(), s.Seconds.ToString() }));
        }
        if (File.Exists(path)) File.Delete(path);
        File.Move(tmp, path);
    }
}

public class PmOptions {
    public bool Decades = true, Genres = true, Artists = true, Mixes = true, Groups = true, Shuffles = true, AlbumArtist = false, Each = true;
    public string GroupText = "", Skip = "", ShuffleSizes = "";
    public int Min = 5;
    public string Order = "Artist", Ext = ".m3u8", SubFolder = "Playlists", OneFolder = "";
    public string[] Roots = new string[0];
}

public class PmList {
    public string Kind { get; set; }      // Decade, Genre, Artist or Mix
    public string Name { get; set; }
    public string Folder { get; set; }
    public string File { get; set; }
    public string State { get; set; }     // New, Changed or Up to date
    public int Missing { get; set; }      // an imported playlist's songs that aren't in your music
    public List<PmSong> Songs { get; set; }
    public PmList() { Songs = new List<PmSong>(); State = ""; }
    public int Count { get { return Songs.Count; } }
    public long Seconds { get { long t = 0; foreach (var s in Songs) t += s.Seconds; return t; } }
    public string Info { get { return Count.ToString("N0") + (Count == 1 ? " song" : " songs") + "  \u00B7  " + PmText.Long(Seconds) + (Missing > 0 ? "  \u00B7  " + Missing.ToString("N0") + " not found" : ""); } }
    public string Where { get { return Kind + "  \u00B7  " + System.IO.Path.GetFileName(File) + "  \u00B7  in " + Folder; } }
}

// Groups the songs into playlists.
public static class PmBuild {
    static readonly Regex Feat = new Regex(@"\s*[\(\[]?\s*\b(feat\.?|ft\.|featuring)\s.*$", RegexOptions.IgnoreCase);
    static readonly Random Rng = new Random();

    public static string ArtistOf(PmSong s, bool albumArtist) {
        string a = albumArtist && s.AlbumArtist.Length > 0 ? s.AlbumArtist : s.Artist;
        return Feat.Replace(a, "").Trim();
    }
    static bool Various(string a) {
        a = a.ToLowerInvariant();
        return a == "various artists" || a == "various" || a == "va" || a == "[various artists]";
    }
    // Songs from before 1950 share one playlist, so do songs from 2010 on; one per decade in between.
    public const string Early = "Before 1950", Late = "2010 onwards";
    public static string DecadeOf(int y) {
        if (y < 1000 || y > DateTime.Now.Year + 1) return null;
        return y < 1950 ? Early : y >= 2010 ? Late : (y / 10 * 10) + "s";
    }
    static string SortKey(string k) { return k.StartsWith(Early) ? "0" + k : k; }   // "Before 1950" first

    public static List<string> SplitList(string text) {
        var l = new List<string>();
        foreach (var t in (text ?? "").Split(',', ';', '\n', '\r')) { var v = t.Trim(); if (v.Length > 0) l.Add(v); }
        return l;
    }

    // "Name = genre, genre" lines; a song is in a group when one of its genres is listed.
    public static List<KeyValuePair<string, HashSet<string>>> ParseGroups(string text) {
        var groups = new List<KeyValuePair<string, HashSet<string>>>();
        foreach (var line in (text ?? "").Split('\n')) {
            int eq = line.IndexOf('=');
            if (eq < 0) eq = line.IndexOf(':');
            if (eq <= 0) continue;
            string name = line.Substring(0, eq).Trim();
            var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var g in line.Substring(eq + 1).Split(',', ';')) { var v = g.Trim(); if (v.Length > 0) set.Add(v); }
            if (name.Length > 0 && set.Count > 0) groups.Add(new KeyValuePair<string, HashSet<string>>(name, set));
        }
        return groups;
    }

    public static List<PmList> Make(List<PmSong> songs, PmOptions o) {
        var all = new List<PmList>();
        foreach (var s in songs) s.SortArtist = ArtistOf(s, o.AlbumArtist);
        // Songs with a genre to leave out are left out of every playlist made here.
        var skip = new HashSet<string>(SplitList(o.Skip), StringComparer.OrdinalIgnoreCase);
        var use = skip.Count == 0 ? songs : songs.FindAll(s => {
            foreach (var g in s.Genre.Split(';')) if (skip.Contains(g.Trim())) return false;
            return true;
        });
        var groups = o.Groups ? ParseGroups(o.GroupText) : new List<KeyValuePair<string, HashSet<string>>>();
        if (o.Each) {
            foreach (var r in o.Roots) {
                var mine = use.FindAll(s => string.Equals(s.Root, r, StringComparison.OrdinalIgnoreCase));
                Scope(mine, System.IO.Path.Combine(r, o.SubFolder), o, all, groups);
            }
        } else if (o.OneFolder.Length > 0) Scope(use, o.OneFolder, o, all, groups);
        return all;
    }

    static void Add(Dictionary<string, PmList> d, string kind, string name, PmSong s) {
        PmList l;
        if (!d.TryGetValue(name, out l)) { l = new PmList { Kind = kind, Name = name }; d[name] = l; }
        l.Songs.Add(s);
    }

    static void Scope(List<PmSong> songs, string folder, PmOptions o, List<PmList> all, List<KeyValuePair<string, HashSet<string>>> groups) {
        var cmp = StringComparer.OrdinalIgnoreCase;
        var grp = new Dictionary<string, PmList>(cmp);
        var dec = new Dictionary<string, PmList>(cmp); var gen = new Dictionary<string, PmList>(cmp);
        var art = new Dictionary<string, PmList>(cmp); var mix = new Dictionary<string, PmList>(cmp);
        foreach (var s in songs) {
            string d = DecadeOf(s.Year);
            string[] gs = s.Genre.Length > 0 ? s.Genre.Split(';') : new string[0];
            if (o.Decades && d != null) Add(dec, "Decade", d, s);
            if (o.Genres) foreach (var g in gs) Add(gen, "Genre", g, s);
            if (o.Artists) { string a = s.SortArtist; if (a.Length > 0 && !Various(a)) Add(art, "Artist", a, s); }
            if (o.Mixes && d != null) foreach (var g in gs) Add(mix, "Mix", d + " " + g, s);
            foreach (var kv in groups) {
                foreach (var g in gs) if (kv.Value.Contains(g.Trim())) { Add(grp, "Group", kv.Key, s); break; }
            }
        }
        var names = new HashSet<string>(cmp);
        foreach (var d in new[] { dec, gen, grp, art, mix }) {
            var keys = new List<string>(d.Keys);
            keys.Sort((x, y) => cmp.Compare(SortKey(x), SortKey(y)));
            foreach (var k in keys) {
                var l = d[k];
                if (l.Songs.Count < Math.Max(1, o.Min)) continue;
                Sort(l.Songs, o.Order);
                l.Folder = folder;
                string baseName = Safe(l.Kind + " - " + l.Name), name = baseName;
                for (int n = 2; !names.Add(name); n++) name = baseName + " (" + n + ")";
                l.File = System.IO.Path.Combine(folder, name + o.Ext);
                all.Add(l);
            }
        }
        // Shuffles: a fresh random pick of so many songs each time the list is worked out.
        if (o.Shuffles) {
            var sizes = new List<int>();
            foreach (var t in SplitList(o.ShuffleSizes)) { int n; if (int.TryParse(t, out n) && n > 0 && !sizes.Contains(n)) sizes.Add(n); }
            sizes.Sort();
            foreach (int n in sizes) {
                if (songs.Count < n) continue;
                var pick = new List<PmSong>(songs);
                Sort(pick, "Shuffle");
                pick.RemoveRange(n, pick.Count - n);
                var l = new PmList { Kind = "Shuffle", Name = n + " songs", Folder = folder, Songs = pick };
                string baseName = Safe("Shuffle - " + l.Name), name = baseName;
                for (int k = 2; !names.Add(name); k++) name = baseName + " (" + k + ")";
                l.File = System.IO.Path.Combine(folder, name + o.Ext);
                all.Add(l);
            }
        }
    }

    public static Dictionary<string, PmSong> PathIndex(List<PmSong> songs) {
        var d = new Dictionary<string, PmSong>(StringComparer.OrdinalIgnoreCase);
        foreach (var s in songs) d[s.Path] = s;
        return d;
    }

    // An imported playlist, in its own order, saved beside the music folder most of its songs are in.
    public static void AddImported(List<PmList> plan, Dictionary<string, PmSong> byPath, PmOptions o, string name, string[] paths, int notFound) {
        AddList(plan, byPath, o, name, paths, notFound, "Imported");
    }

    // Songs whose artist, title, album, genre, year or file name hold every word typed, sorted by artist and album.
    public static int LastFound;
    public static List<PmSong> Find(List<PmSong> songs, string text, int max) {
        var terms = (text ?? "").ToLowerInvariant().Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
        var r = new List<PmSong>();
        foreach (var s in songs) {
            if (terms.Length > 0) {
                string hay = (s.Artist + " " + s.AlbumArtist + " " + s.Title + " " + s.Album + " " + s.Genre + " " + (s.Year > 0 ? s.Year.ToString() : "") + " " +
                              System.IO.Path.GetFileNameWithoutExtension(s.Path)).ToLowerInvariant();
                bool ok = true;
                foreach (var t in terms) if (hay.IndexOf(t, StringComparison.Ordinal) < 0) { ok = false; break; }
                if (!ok) continue;
            }
            r.Add(s);
        }
        LastFound = r.Count;
        Sort(r, "Artist");
        if (r.Count > max) r.RemoveRange(max, r.Count - max);
        return r;
    }

    // An imported or hand-made playlist, in its own order, saved beside the music folder most of its songs are in.
    public static void AddList(List<PmList> plan, Dictionary<string, PmSong> byPath, PmOptions o, string name, string[] paths, int notFound, string kind) {
        var l = new PmList { Kind = kind, Name = name, Missing = notFound };
        var roots = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var p in paths) {
            PmSong s;
            if (byPath.TryGetValue(p, out s)) { l.Songs.Add(s); int n; roots.TryGetValue(s.Root, out n); roots[s.Root] = n + 1; }
            else l.Missing++;                       // gone since it was imported
        }
        string folder = null;
        if (o.Each) {
            int most = -1;
            foreach (var r in o.Roots) { int n; roots.TryGetValue(r, out n); if (n > most) { most = n; folder = System.IO.Path.Combine(r, o.SubFolder); } }
        } else if (o.OneFolder.Length > 0) folder = o.OneFolder;
        if (folder == null) return;
        l.Folder = folder;
        string baseName = Safe(name), file = System.IO.Path.Combine(folder, baseName + o.Ext);
        for (int n = 2; plan.Exists(x => string.Equals(x.File, file, StringComparison.OrdinalIgnoreCase)); n++)
            file = System.IO.Path.Combine(folder, baseName + " (" + n + ")" + o.Ext);
        l.File = file;
        plan.Add(l);
    }

    public static string Safe(string name) {
        var sb = new StringBuilder();
        foreach (char c in name) {
            if (c == '/' || c == '\\') sb.Append('-');
            else if (Array.IndexOf(System.IO.Path.GetInvalidFileNameChars(), c) >= 0) sb.Append('_');
            else sb.Append(c);
        }
        string s = sb.ToString().Trim().TrimEnd('.', ' ');
        return s.Length > 120 ? s.Substring(0, 120).TrimEnd() : s;
    }

    static int Cmp(string a, string b) { return string.Compare(a, b, StringComparison.CurrentCultureIgnoreCase); }

    static void Sort(List<PmSong> l, string order) {
        if (order == "Shuffle") {
            lock (Rng) for (int i = l.Count - 1; i > 0; i--) { int j = Rng.Next(i + 1); var t = l[i]; l[i] = l[j]; l[j] = t; }
            return;
        }
        Comparison<PmSong> byAlbum = (a, b) => {
            int c = Cmp(a.SortArtist, b.SortArtist); if (c != 0) return c;
            c = Cmp(a.Album, b.Album); if (c != 0) return c;
            c = a.Disc.CompareTo(b.Disc); if (c != 0) return c;
            c = a.Track.CompareTo(b.Track); if (c != 0) return c;
            return Cmp(a.ShownTitle, b.ShownTitle);
        };
        if (order == "Year") l.Sort((a, b) => { int c = (a.Year == 0 ? 9999 : a.Year).CompareTo(b.Year == 0 ? 9999 : b.Year); return c != 0 ? c : byAlbum(a, b); });
        else if (order == "Title") l.Sort((a, b) => { int c = Cmp(a.ShownTitle, b.ShownTitle); return c != 0 ? c : byAlbum(a, b); });
        else l.Sort(byAlbum);
    }
}

// Reads other playlists (.m3u, .m3u8, .pls, .wpl, .zpl, .xspf) and finds their songs in your music.
public class PmEntry { public string Path = ""; public string Hint = ""; }

public static class PmImport {
    static string Text(string file) {
        byte[] b = File.ReadAllBytes(file);
        if (b.Length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) return Encoding.UTF8.GetString(b, 3, b.Length - 3);
        if (b.Length >= 2 && b[0] == 0xFF && b[1] == 0xFE) return Encoding.Unicode.GetString(b, 2, b.Length - 2);
        if (b.Length >= 2 && b[0] == 0xFE && b[1] == 0xFF) return Encoding.BigEndianUnicode.GetString(b, 2, b.Length - 2);
        try { return new UTF8Encoding(false, true).GetString(b); }        // UTF-8 without a BOM
        catch (Exception) { return Encoding.Default.GetString(b); }       // an older ANSI .m3u
    }

    static string Resolve(string dir, string p) {
        p = (p ?? "").Trim();
        if (p.Length == 0) return "";
        if (p.StartsWith("file:", StringComparison.OrdinalIgnoreCase)) { try { p = new Uri(p).LocalPath; } catch (Exception) { return p; } }
        else if (Regex.IsMatch(p, @"^[A-Za-z][A-Za-z0-9+.\-]+://")) return p;     // a web stream: never in your music
        p = p.Replace('/', '\\');
        try { if (!(p.Length > 1 && p[1] == ':') && !p.StartsWith("\\\\")) p = System.IO.Path.GetFullPath(System.IO.Path.Combine(dir, p.TrimStart('\\'))); }
        catch (Exception) { /* deliberate: an odd path is kept as written and shows as not found */ }
        return p;
    }

    public static List<PmEntry> Parse(string file) {
        var list = new List<PmEntry>();
        string dir = System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(file));
        string ext = System.IO.Path.GetExtension(file).ToLowerInvariant();
        string text = Text(file);
        if (ext == ".pls") {
            var paths = new SortedDictionary<int, string>(); var titles = new Dictionary<int, string>();
            foreach (var raw in text.Split('\n')) {
                var m = Regex.Match(raw.Trim(), @"^(File|Title)(\d+)=(.*)$", RegexOptions.IgnoreCase);
                if (!m.Success) continue;
                int n = int.Parse(m.Groups[2].Value);
                if (m.Groups[1].Value.ToLowerInvariant() == "file") paths[n] = m.Groups[3].Value; else titles[n] = m.Groups[3].Value.Trim();
            }
            foreach (var kv in paths) { string t; titles.TryGetValue(kv.Key, out t); list.Add(new PmEntry { Path = Resolve(dir, kv.Value), Hint = t ?? "" }); }
        } else if (ext == ".wpl" || ext == ".zpl" || ext == ".xspf") {
            var doc = new System.Xml.XmlDocument();
            doc.XmlResolver = null;
            doc.LoadXml(text);
            if (ext == ".xspf") {
                foreach (System.Xml.XmlNode t in doc.GetElementsByTagName("track")) {
                    string loc = "", creator = "", title = "";
                    foreach (System.Xml.XmlNode c in t.ChildNodes) {
                        if (c.LocalName == "location" && loc.Length == 0) loc = c.InnerText;
                        else if (c.LocalName == "creator") creator = c.InnerText.Trim();
                        else if (c.LocalName == "title") title = c.InnerText.Trim();
                    }
                    list.Add(new PmEntry { Path = Resolve(dir, loc), Hint = creator.Length > 0 && title.Length > 0 ? creator + " - " + title : title });
                }
            } else {
                foreach (System.Xml.XmlNode m in doc.GetElementsByTagName("media")) {
                    var a = m.Attributes["src"];
                    if (a != null) list.Add(new PmEntry { Path = Resolve(dir, a.Value) });
                }
            }
        } else {
            string hint = "";
            foreach (var raw in text.Split('\n')) {
                string l = raw.Trim();
                if (l.Length == 0) continue;
                if (l.StartsWith("#")) {
                    if (l.StartsWith("#EXTINF", StringComparison.OrdinalIgnoreCase)) { int c = l.IndexOf(','); hint = c >= 0 ? l.Substring(c + 1).Trim() : ""; }
                    continue;
                }
                list.Add(new PmEntry { Path = Resolve(dir, l), Hint = hint });
                hint = "";
            }
        }
        return list;
    }

    static string Norm(string s) {
        var sb = new StringBuilder();
        foreach (char c in (s ?? "").ToLowerInvariant()) if (char.IsLetterOrDigit(c)) sb.Append(c);
        return sb.ToString();
    }

    // Each entry's song: the same file; else the same file name in the same folders (a playlist made on another
    // PC, drive or NAS); else the same artist and title. What can't be found goes in notFound.
    public static List<PmSong> Match(List<PmEntry> entries, List<PmSong> songs, List<string> notFound) {
        var byPath = PmBuild.PathIndex(songs);
        var byName = new Dictionary<string, List<PmSong>>(StringComparer.OrdinalIgnoreCase);
        var byTag = new Dictionary<string, PmSong>();
        foreach (var s in songs) {
            string n = System.IO.Path.GetFileName(s.Path);
            List<PmSong> l;
            if (!byName.TryGetValue(n, out l)) { l = new List<PmSong>(); byName[n] = l; }
            l.Add(s);
            string k = Norm(s.Artist) + "|" + Norm(s.ShownTitle);
            if (!byTag.ContainsKey(k)) byTag[k] = s;
        }
        var found = new List<PmSong>();
        foreach (var e in entries) {
            PmSong hit = null;
            if (e.Path.Length > 0 && !byPath.TryGetValue(e.Path, out hit)) {
                var segs = e.Path.Split('\\');
                List<PmSong> cands;
                if (byName.TryGetValue(segs[segs.Length - 1], out cands)) {
                    int best = -1;
                    foreach (var s in cands) {
                        var ss = s.Path.Split('\\');
                        int k = 0;
                        while (k < ss.Length && k < segs.Length && string.Equals(ss[ss.Length - 1 - k], segs[segs.Length - 1 - k], StringComparison.OrdinalIgnoreCase)) k++;
                        if (k > best) { best = k; hit = s; }
                    }
                    if (best < 2 && cands.Count > 1) hit = null;     // the same file name in several folders, nothing else to go on
                }
            }
            if (hit == null) {
                string hint = e.Hint;
                if (hint.Length == 0 && e.Path.Length > 0) {
                    try { hint = Regex.Replace(System.IO.Path.GetFileNameWithoutExtension(e.Path), @"^\d+[\s.\-_]*", ""); } catch (Exception) { /* deliberate: no hint from the file name */ }
                }
                int d = hint.IndexOf(" - ");
                if (d > 0) byTag.TryGetValue(Norm(hint.Substring(0, d)) + "|" + Norm(hint.Substring(d + 3)), out hit);
            }
            if (hit != null) found.Add(hit);
            else notFound.Add(e.Hint.Length > 0 ? e.Hint : e.Path);
        }
        return found;
    }
}

// Writes the playlists. A file is only rewritten when what it would hold has changed.
public static class PmWrite {
    public static string Relative(string folder, string file) {
        string a = System.IO.Path.GetFullPath(folder).TrimEnd('\\'), b = System.IO.Path.GetFullPath(file);
        if (!string.Equals(System.IO.Path.GetPathRoot(a), System.IO.Path.GetPathRoot(b), StringComparison.OrdinalIgnoreCase)) return null;
        var fa = a.Split('\\'); var fb = b.Split('\\');
        int i = 0;
        while (i < fa.Length && i < fb.Length - 1 && string.Equals(fa[i], fb[i], StringComparison.OrdinalIgnoreCase)) i++;
        var sb = new StringBuilder();
        for (int k = i; k < fa.Length; k++) sb.Append("..\\");
        sb.Append(string.Join("\\", fb, i, fb.Length - i));
        return sb.ToString();
    }

    static string Ref(string folder, string path, string style) {
        if (style == "Full") return path;
        string r = Relative(folder, path);
        if (r == null) return path;                 // another drive: only a full path can reach it
        return style == "Slash" ? r.Replace('\\', '/') : r;
    }

    public static byte[] Bytes(PmList l, string style) {
        var sb = new StringBuilder("#EXTM3U\r\n");
        foreach (var s in l.Songs) {
            sb.Append("#EXTINF:").Append(s.Seconds > 0 ? s.Seconds : -1).Append(',').Append(s.Line).Append("\r\n");
            sb.Append(Ref(l.Folder, s.Path, style)).Append("\r\n");
        }
        bool utf8 = l.File.EndsWith(".m3u8", StringComparison.OrdinalIgnoreCase);
        return (utf8 ? new UTF8Encoding(false) : Encoding.Default).GetBytes(sb.ToString());
    }

    static bool Same(string file, byte[] b) {
        var fi = new FileInfo(file);
        if (!fi.Exists || fi.Length != b.Length) return false;
        var old = System.IO.File.ReadAllBytes(file);
        for (int i = 0; i < b.Length; i++) if (old[i] != b[i]) return false;
        return true;
    }

    public static void Check(List<PmList> lists, string style) {
        foreach (var l in lists) {
            try { l.State = !System.IO.File.Exists(l.File) ? "New" : Same(l.File, Bytes(l, style)) ? "Up to date" : "Changed"; }
            catch (Exception) { l.State = "New"; }
        }
    }

    // 0 = already up to date, 1 = new, 2 = changed.
    public static int Save(PmList l, string style) {
        var b = Bytes(l, style);
        bool had = System.IO.File.Exists(l.File);
        if (had && Same(l.File, b)) return 0;
        Directory.CreateDirectory(l.Folder);
        System.IO.File.WriteAllBytes(l.File, b);
        return had ? 2 : 1;
    }
}
'@
}
#endregion TAGS

# ---------------------------------------------------------------------------
#  Help
# ---------------------------------------------------------------------------
$script:HelpText = @'
=== Getting started
## What it does
Playlist Maker reads the tags of the MP3s in your music folders and makes playlists from them: one for each decade, each genre and each artist, and mixes such as "1980s Rock". It only writes playlist files; your music is only read, never changed.
## 1. Add your music folders
Add folder... adds a folder of music (everything under it is read, folders inside folders too). Remove folder takes the selected one off the list; nothing on the disk is touched.
## 2. Read music
Press Read music. The first time it reads every MP3, which can take a few minutes for a big collection (longer from a NAS). It remembers what it read, so next time only new and changed files are read. Stop ends a read early.
## 3. Check the list
The list shows every playlist that would be made, how many songs it has and how long it plays.
- "New" playlists don't exist yet, "Changed" ones will be updated and "Up to date" ones are left alone.
- The buttons above the list show one kind at a time, and the search box finds a playlist by name; Clear (or Esc) empties it.
- Double-click a playlist to see its songs.
## 4. Save playlists
Save playlists writes them.
- Playlists it made before that are no longer wanted (an artist with too few songs now, say) go to the Recycle Bin.
- If a playlist with the same name is already there and Playlist Maker didn't make it, it asks before replacing it; if you keep it, it is left alone from then on (shown as Kept), and you aren't asked again.

=== Your playlists
## Making your own
New playlist... makes one by hand, after Read music.
- Search your songs on the left (artist, song, album, year or genre; several words narrow it down; Clear empties the search box).
- Pick them (Ctrl or Shift + click for several) and press Add, or double-click a song. Add all shown adds every song the search is showing.
- On the right, Move up and Move down change the order, and Remove (or the Delete key) takes songs out.
- Give it a name and press Save.
Your playlists show under My playlists and are saved with the others in your choice of paths and file type. Double-click one to change it or delete it.
## Importing playlists
Import playlists... brings in playlists you already have (.m3u, .m3u8, .pls, .wpl, .zpl and .xspf), after Read music.
- Each song is found in your music folders: the same file, or the same file in the same folders on another drive, PC or NAS, or else the same artist and title. Songs that can't be found are listed and left out.
- An imported playlist keeps its own order and name, shows under Imported, and is saved with the others in your choice of paths and file type, beside the music folder most of its songs are in.
- Importing one with the same name again replaces it.
- To take one off the list, pick it and press Remove from list (or the Delete key), or double-click it and press Remove from list there. Its playlist file is kept where it is: Playlist Maker no longer changes it or sends it to the Recycle Bin.
The playlist you imported it from is never touched.

=== Which playlists
## Playlists to make
- Tick the kinds you want. Decades makes one playlist for each decade, and Decade and genre mixes makes one for each decade and genre together, such as "1980s Rock".
- "Fewest songs in a playlist" leaves out small ones, such as an artist with only one or two songs.
- A song with several genres (Rock;Pop) goes in each of them.
## Genre groups
A group puts several genres in one playlist, such as "Dance floor" (Dance, Disco, House, Trance ...) or "All Rock" (every kind of rock and metal). Edit groups... changes them: one group per line, its name, an equals sign, then its genres separated by commas. "Start again from the usual groups" puts the starting groups back.
## Shuffles
A shuffle is a random pick of so many songs, such as 100. Type the sizes you want, separated by commas (10, 15, 25, 50, 100, 250); each makes its own playlist ("Shuffle - 100 songs"). It is a new pick each time the list is worked out, so each save gives you a fresh one.
## Leaving out genres
Songs with any of the genres listed under "Leave out songs of these genres" (Spoken Word, Comedy and the like) are left out of every playlist made here, but not out of imported ones.
## Which tags are used
- Decades come from the year tag: everything before 1950 shares one playlist ("Before 1950"), then there is one for each decade from the 1950s to the 2000s, and everything from 2010 on shares "2010 onwards".
- When a song has an original year as well (a remaster or a best-of, say), that one is used, so a 1979 song on a 2011 reissue goes in the 1970s.
- Artist playlists go by the song's artist ("feat." guests are left off) or, if you choose, by the album artist. "Various Artists" never gets a playlist of its own.
- Songs with no year, genre or artist are left out of those playlists; the status bar says how many, and clicking it lists them so you can fix their tags.

=== Saving
## Paths in the playlists
- Relative paths (the default) are written from the playlist to the song, such as ..\Artist\Album\01 Song.mp3. They keep working when the music folder is copied to a NAS, another PC or a phone, as long as the playlists stay in the same place within it.
- "For NAS and phones" writes them with / instead of \, which some NAS and phone players need.
- Full paths (C:\Users\You\Music\...) only work on this PC.
- A song on a different drive from the playlist always gets a full path.
## File type
.m3u8 is saved as UTF-8 and keeps names with accents (Beyoncé, Motörhead) right. Use .m3u only for an old player that won't open .m3u8; letters it can't store are written as ?.
## Where they are saved
You decide.
- "A folder I choose" (the usual way) puts all the playlists in one folder you pick: the first Save playlists asks for it, and Choose... changes it.
- "A folder inside each music folder" instead gives each music folder its own playlists, in a folder inside it (Playlists, unless you name another), made from that folder's songs only.
- Changing where they go moves them: the next save puts them in the new place and sends the old ones to the Recycle Bin.
- Open playlists folder shows them in Explorer.

=== Music servers
## Gonic, Subsonic, Jellyfin, Plex
Set up... under Music servers sends the playlists to your music servers as well, each time you press Save playlists, so they play in the servers' own apps (on a phone too). Tick the kinds to send (Artists and Shuffles are off at first: the servers already list artists, and a shuffle would be sent again every save).
## Your music folders on the server
Songs are matched by their files, so a server must have the same music. Each server also needs your music folders as it sees them: one line for each, the folder on this PC, an equals sign, then the same folder on the server, such as D:\Music = /music/main
## Each server
- Gonic: its playlists folder (GONIC_PLAYLISTS_PATH) as this PC sees it, such as a NAS share, and the user number (the first user is 1). Each playlist is written there as an .m3u file, which Gonic picks up straight away. Check shows how a song will be listed.
- Subsonic (or Airsonic): the folder set as its playlists folder (Settings, General), as this PC sees it. Each playlist is written there as an .m3u file, which Subsonic loads by itself (it checks now and then, so it can take a while). Check shows how a song will be listed.
- Jellyfin: its address (such as http://nas:8096) and an API key (Dashboard, API Keys). Test connects and says how many of your songs it finds.
- Plex: its address (such as http://nas:32400) and your Plex token (in Plex Web, open a song's ... menu, Get Info, View XML: it is the X-Plex-Token at the end of the address). Test connects and says how many of your songs it finds.
Only playlists sent from here are ever changed or removed on a server; your own playlists there are left alone. Keys and tokens are kept encrypted for your Windows user.

=== More
## Look
The Look button switches between Light, Dark and the same as Windows, from the next start.
## Opening Help
Press F1 (or the Help button) to open this Help.
'@

function Show-Help {
    <# Help, one page per topic (buttons along the top). -Topic opens a page, such as More. #>
    param([string]$Topic = 'Getting started', $Owner = $script:Window)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1100" Height="880" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14.5" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="24,18,24,16">
    <WrapPanel x:Name="HelpTabs" DockPanel.Dock="Top" Margin="0,0,0,14"/>
    <Button x:Name="HelpClose" DockPanel.Dock="Bottom" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,14,0,0" IsCancel="True" IsDefault="True"/>
    <Border BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="0,10,0,0">
      <ScrollViewer x:Name="HelpScroll" VerticalScrollBarVisibility="Auto"><StackPanel x:Name="HelpHost" Margin="0,0,14,0" MaxWidth="880" HorizontalAlignment="Left"/></ScrollViewer>
    </Border>
  </DockPanel>
</Window>
'@.Replace('STYLES', $script:Styles)
    $w = New-XamlWindow $x $Owner
    $w.Title = "$script:AppName Help"
    $pages = [ordered]@{}
    $name = ''
    foreach ($line in ($script:HelpText -split "`r?`n")) {
        if ($line -match '^=== (.+)$') { $name = $Matches[1]; $pages[$name] = New-Object System.Collections.Generic.List[string]; continue }
        if ($name) { $pages[$name].Add($line) }
    }
    $state = @{ Window = $w; Pages = $pages; Host = $w.FindName('HelpHost'); Scroll = $w.FindName('HelpScroll'); Tabs = $w.FindName('HelpTabs'); Buttons = @{} }
    $state.Show = {
        param($st, [string]$Page)
        $hostPanel = $st.Host
        $hostPanel.Children.Clear()
        foreach ($k in $st.Buttons.Keys) {
            $b = $st.Buttons[$k]
            if ($k -eq $Page) { $b.Style = $st.Window.FindResource('Accent') } else { $b.ClearValue([Windows.FrameworkElement]::StyleProperty) }
        }
        $title = New-Object Windows.Controls.TextBlock
        $title.Text = $Page; $title.FontSize = 22; $title.FontWeight = 'SemiBold'; $title.Margin = '0,0,0,4'
        [void]$hostPanel.Children.Add($title)
        foreach ($line in $st.Pages[$Page]) {
            if (-not $line.Trim()) { continue }
            $tb = New-Object Windows.Controls.TextBlock
            $tb.TextWrapping = 'Wrap'; $tb.LineHeight = 22
            if ($line -match '^## (.+)$') {
                $tb.Text = $Matches[1]; $tb.FontWeight = 'SemiBold'; $tb.FontSize = 16; $tb.Foreground = Get-Brush 'Accent'; $tb.Margin = '0,16,0,6'
                [void]$hostPanel.Children.Add($tb); continue
            }
            $mark = ''
            if ($line -match '^(\d+)\. (.+)$') { $mark = "$($Matches[1])."; $line = $Matches[2] }
            elseif ($line -match '^- (.+)$') { $mark = [string][char]0x2022; $line = $Matches[1] }
            if ($mark) {
                $row = New-Object Windows.Controls.DockPanel
                $row.Margin = '6,2,0,4'
                $m = New-Object Windows.Controls.TextBlock
                $m.Text = $mark; $m.Width = 26; $m.Foreground = Get-Brush 'Accent'; $m.FontWeight = 'SemiBold'; $m.LineHeight = 22
                [Windows.Controls.DockPanel]::SetDock($m, 'Left')
                $tb.Text = $line
                [void]$row.Children.Add($m); [void]$row.Children.Add($tb)
                [void]$hostPanel.Children.Add($row); continue
            }
            $tb.Text = $line; $tb.Margin = '0,0,0,6'
            [void]$hostPanel.Children.Add($tb)
        }
        $st.Scroll.ScrollToTop()
    }
    foreach ($p in $pages.Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $p; $b.Margin = '0,0,8,8'; $b.MinWidth = 90; $b.Tag = @{ St = $state; Page = $p }
        $b.Add_Click({ & $this.Tag.St.Show $this.Tag.St $this.Tag.Page })
        $state.Buttons[$p] = $b
        [void]$state.Tabs.Children.Add($b)
    }
    if (-not $pages.Contains($Topic)) { $Topic = @($pages.Keys)[0] }
    & $state.Show $state $Topic
    $w.FindName('HelpClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}

# ---------------------------------------------------------------------------
#  Genre groups: edited as text, one group per line
# ---------------------------------------------------------------------------
function Show-GroupEditor {
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="900" Height="520" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="20,16,20,14">
    <TextBlock DockPanel.Dock="Top" TextWrapping="Wrap" LineHeight="20" Margin="0,0,0,10">
      One group per line: its name, an equals sign, then the genres in it, separated by commas. A song is in a group when one of its genres is listed (capitals don't matter). Each group makes a playlist called "Group - name".
    </TextBlock>
    <DockPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
      <Button x:Name="GeReset" DockPanel.Dock="Left" Content="Start again from the usual groups"/>
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
        <Button x:Name="GeSave" Content="Save" Style="{StaticResource Accent}" MinWidth="80" IsDefault="False"/>
        <Button x:Name="GeCancel" Content="Cancel" MinWidth="80" Margin="0" IsCancel="True"/>
      </StackPanel>
      <TextBlock/>
    </DockPanel>
    <TextBox x:Name="GeText" AcceptsReturn="True" TextWrapping="NoWrap" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" VerticalContentAlignment="Top" Padding="10,8"/>
  </DockPanel>
</Window>
'@.Replace('STYLES', $script:Styles)
    $w = New-XamlWindow $x $script:Window
    $w.Title = 'Genre groups'
    $box = $w.FindName('GeText')
    $box.Text = ([string]$script:Settings.GroupText) -replace "`r?`n", "`r`n"
    $w.FindName('GeReset').Add_Click({ $box.Text = $script:DefaultGroups -replace "`r?`n", "`r`n" })
    $w.FindName('GeCancel').Add_Click({ $w.Close() })
    $w.FindName('GeSave').Add_Click({
        $script:Settings.GroupText = ($box.Text -replace "`r", '').Trim()
        Save-AppSetting
        $n = [PmBuild]::ParseGroups($script:Settings.GroupText).Count
        $w.Close()
        Update-Plan
        Set-Status "Saved $n genre group$(if ($n -ne 1) { 's' })."
    })
    [void]$w.ShowDialog()
}

# ---------------------------------------------------------------------------
#  A list of songs (a playlist's songs, or the songs missing tags)
# ---------------------------------------------------------------------------
function Show-SongList {
    param([string]$Title, [string]$Heading, $Songs, $Imported)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="760" Height="620" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="18,16,18,14">
    <TextBlock x:Name="SlHead" DockPanel.Dock="Top" FontSize="16" FontWeight="SemiBold" TextWrapping="Wrap" Margin="4,0,0,10"/>
    <DockPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
      <Button x:Name="SlClose" DockPanel.Dock="Right" Content="Close" MinWidth="80" Margin="0" IsCancel="True" IsDefault="True"/>
      <Button x:Name="SlOpen" DockPanel.Dock="Right" Content="Show in Explorer" IsEnabled="False"/>
      <Button x:Name="SlForget" DockPanel.Dock="Right" Content="Remove from list" Visibility="Collapsed"/>
      <TextBlock x:Name="SlNote" Foreground="{Soft}" VerticalAlignment="Center" TextWrapping="Wrap" Margin="4,0,12,0"/>
    </DockPanel>
    <ListBox x:Name="SlList" BorderThickness="0" Background="Transparent" ScrollViewer.HorizontalScrollBarVisibility="Disabled"
             VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling">
      <ListBox.ItemTemplate><DataTemplate>
        <StackPanel>
          <TextBlock Text="{Binding Line}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
          <TextBlock Text="{Binding Info}" Foreground="{Soft}" FontSize="12" TextTrimming="CharacterEllipsis" Margin="0,1,0,0"/>
        </StackPanel>
      </DataTemplate></ListBox.ItemTemplate>
    </ListBox>
  </DockPanel>
</Window>
'@.Replace('STYLES', $script:Styles)
    $w = New-XamlWindow $x $script:Window
    $w.Title = $Title
    $w.FindName('SlHead').Text = $Heading
    $list = $w.FindName('SlList'); $open = $w.FindName('SlOpen')
    $list.ItemsSource = $Songs
    $w.FindName('SlNote').Text = 'Double-click a song (or Show in Explorer) to see its file.'
    if ($Imported) {
        $forget = $w.FindName('SlForget')
        $forget.Visibility = 'Visible'
        $forget.ToolTip = "Take this playlist off Playlist Maker's list. Its playlist file stays where it is."
        if ($Imported.Missing -eq 1) { $w.FindName('SlNote').Text = "1 of its songs wasn't found in your music folders, so it's left out." }
        elseif ($Imported.Missing) { $w.FindName('SlNote').Text = "$($Imported.Missing) of its songs weren't found in your music folders, so they're left out." }
        $forget.Add_Click({
            $sl = [Windows.Window]::GetWindow($this)
            if (Remove-Import $Imported $sl) { $sl.Close() }
        })
    }
    $list.Add_SelectionChanged({ $open.IsEnabled = [bool]$list.SelectedItem })
    $show = { if ($list.SelectedItem) { Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$($list.SelectedItem.Path)`"" } }
    $open.Add_Click($show)
    $list.Add_MouseDoubleClick($show)
    $w.FindName('SlClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}

# ---------------------------------------------------------------------------
#  Main window
# ---------------------------------------------------------------------------
$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1230" Height="780" MinWidth="900" MinHeight="560" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="14" Background="{Page}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel x:Name="Root">
    <Border DockPanel.Dock="Bottom" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="18,12" MinHeight="64">
      <DockPanel VerticalAlignment="Center">
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnOpen" Content="Open playlists folder" IsEnabled="False"/>
          <Button x:Name="BtnLook"/>
          <Button x:Name="BtnHelp" Content="Help" ToolTip="Help (F1)"/>
          <Button x:Name="BtnAbout" Content="About" Margin="0"/>
        </StackPanel>
        <TextBlock x:Name="TxtStatus" VerticalAlignment="Center" TextWrapping="Wrap" LineHeight="20" Foreground="{Soft}" Margin="0,0,16,0"/>
      </DockPanel>
    </Border>
    <ProgressBar x:Name="Progress" DockPanel.Dock="Bottom" Height="3" Foreground="{Accent}" Background="{Line}" BorderThickness="0" Visibility="Hidden"/>
    <Grid Margin="18,16,18,14">
      <Grid.ColumnDefinitions><ColumnDefinition Width="420"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>

      <!-- Left: music folders and options -->
      <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="8">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel Margin="18,4,18,18">
            <TextBlock Text="Music folders" Style="{StaticResource Head}" Margin="0,14,0,6"/>
            <Border BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Background="{Field}">
              <Grid MinHeight="92">
                <TextBlock x:Name="TxtNoFolders" Text="No folders yet: press Add folder..." Foreground="{Soft}" Margin="10,8" TextWrapping="Wrap"/>
                <ListBox x:Name="LstFolders" BorderThickness="0" Background="Transparent" MaxHeight="150" Margin="2" ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
              </Grid>
            </Border>
            <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
              <Button x:Name="BtnAdd" Content="Add folder..."/>
              <Button x:Name="BtnRemove" Content="Remove folder" IsEnabled="False" Margin="0"/>
            </StackPanel>

            <TextBlock Text="Playlists to make" Style="{StaticResource Head}"/>
            <CheckBox x:Name="ChkDecades" Content="Decades (Before 1950 ... 2010 onwards)"/>
            <CheckBox x:Name="ChkGenres" Content="One for each genre"/>
            <CheckBox x:Name="ChkArtists" Content="One for each artist"/>
            <CheckBox x:Name="ChkMixes" Content="Decade and genre mixes (1980s Rock ...)"/>
            <DockPanel>
              <Button x:Name="BtnGroups" DockPanel.Dock="Right" Content="Edit groups..." Margin="8,6,0,0" Padding="10,4"/>
              <CheckBox x:Name="ChkGroups" Content="Genre groups (Dance floor ...)"/>
            </DockPanel>
            <DockPanel Margin="0,8,0,0">
              <CheckBox x:Name="ChkShuffles" DockPanel.Dock="Left" Content="Shuffles of" Margin="0"/>
              <TextBlock DockPanel.Dock="Right" Text="songs" VerticalAlignment="Center" Margin="8,0,0,0"/>
              <TextBox x:Name="TxtShuffles" Height="32" Margin="10,0,0,0" ToolTip="How many songs in each shuffle, such as 10, 15, 25, 50, 100, 250. Each size makes its own playlist."/>
            </DockPanel>
            <DockPanel Margin="0,12,0,0">
              <TextBox x:Name="TxtMin" DockPanel.Dock="Right" Width="64" Height="32" TextAlignment="Center" MaxLength="4"/>
              <TextBlock Text="Fewest songs in a playlist" VerticalAlignment="Center"/>
            </DockPanel>
            <TextBlock Text="Leave out songs of these genres" Style="{StaticResource Label}"/>
            <TextBox x:Name="TxtSkip" Height="32" Margin="0,4,0,0" ToolTip="Songs with any of these genres are left out of the playlists made here (not of imported ones). Separate them with commas."/>

            <TextBlock Text="Options" Style="{StaticResource Head}"/>
            <TextBlock Text="Songs in order of" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbOrder">
              <ComboBoxItem Tag="Artist" Content="Artist, album and track"/>
              <ComboBoxItem Tag="Year" Content="Year, oldest first"/>
              <ComboBoxItem Tag="Title" Content="Song title"/>
              <ComboBoxItem Tag="Shuffle" Content="Shuffled (new order each save)"/>
            </ComboBox>
            <TextBlock Text="Artist playlists go by" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbArtist">
              <ComboBoxItem Tag="Artist" Content="The song's artist"/>
              <ComboBoxItem Tag="AlbumArtist" Content="The album artist"/>
            </ComboBox>
            <TextBlock Text="Paths in the playlists" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbPaths">
              <ComboBoxItem Tag="Relative" Content="Relative (..\Artist\Song.mp3)"/>
              <ComboBoxItem Tag="Slash" Content="Relative, for NAS and phones (../Artist/Song.mp3)"/>
              <ComboBoxItem Tag="Full" Content="Full paths (only work on this PC)"/>
            </ComboBox>
            <TextBlock Text="File type" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbType">
              <ComboBoxItem Tag=".m3u8" Content=".m3u8 (UTF-8, keeps accents right)"/>
              <ComboBoxItem Tag=".m3u" Content=".m3u (for older players)"/>
            </ComboBox>
            <TextBlock Text="Save playlists to" Style="{StaticResource Label}"/>
            <ComboBox x:Name="CmbSave">
              <ComboBoxItem Tag="One" Content="A folder I choose"/>
              <ComboBoxItem Tag="Each" Content="A folder inside each music folder"/>
            </ComboBox>
            <DockPanel x:Name="PanelSub" Margin="0,8,0,0">
              <TextBlock Text="Folder name" DockPanel.Dock="Left" VerticalAlignment="Center" Foreground="{Soft}" Margin="0,0,10,0"/>
              <TextBox x:Name="TxtSub" Height="32"/>
            </DockPanel>
            <DockPanel x:Name="PanelOne" Margin="0,8,0,0">
              <Button x:Name="BtnOne" DockPanel.Dock="Right" Content="Choose..." Margin="8,0,0,0"/>
              <TextBox x:Name="TxtOne" Height="32" IsReadOnly="True"/>
            </DockPanel>
            <TextBlock Text="Music servers (Gonic, Subsonic, Jellyfin, Plex)" Style="{StaticResource Label}"/>
            <DockPanel Margin="0,4,0,0">
              <Button x:Name="BtnServers" DockPanel.Dock="Right" Content="Set up..." Margin="8,0,0,0" ToolTip="Send the playlists to Gonic, Jellyfin or Plex too, each time you save"/>
              <TextBox x:Name="TxtServers" Height="32" IsReadOnly="True"/>
            </DockPanel>
          </StackPanel>
        </ScrollViewer>
      </Border>

      <!-- Right: the playlists that would be made -->
      <DockPanel Grid.Column="1" Margin="14,0,0,0">
        <DockPanel DockPanel.Dock="Top">
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
            <Button x:Name="BtnForget" Content="Remove from list" Visibility="Collapsed" ToolTip="Take the imported playlist you picked off this list. Its playlist file stays where it is (Delete key)"/>
            <Button x:Name="BtnNew" Content="New playlist..." ToolTip="Make your own playlist: pick songs from your music and put them in your order"/>
            <Button x:Name="BtnImport" Content="Import playlists..." ToolTip="Bring in playlists you already have (.m3u, .m3u8, .pls, .wpl, .zpl, .xspf)"/>
            <Button x:Name="BtnRead" Content="Read music" Style="{StaticResource Accent}" MinWidth="110"/>
            <Button x:Name="BtnSave" Content="Save playlists" Style="{StaticResource Accent}" MinWidth="120" Margin="0" IsEnabled="False"/>
          </StackPanel>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="Playlists" FontSize="20" FontWeight="SemiBold"/>
            <TextBlock x:Name="TxtSummary" Foreground="{Soft}" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
        </DockPanel>
        <DockPanel DockPanel.Dock="Top" Margin="0,14,0,4">
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Top">
            <Grid Width="210">
              <TextBox x:Name="TxtSearch" Height="32" ToolTip="Find a playlist by name"/>
              <StackPanel x:Name="TxtSearchHint" Orientation="Horizontal" Margin="11,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False">
                <TextBlock Text="&#xE721;" FontFamily="Segoe MDL2 Assets" FontSize="12" Foreground="{Soft}" VerticalAlignment="Center" Margin="0,1,8,0"/>
                <TextBlock Text="Find a playlist" Foreground="{Soft}" VerticalAlignment="Center"/>
              </StackPanel>
            </Grid>
            <Button x:Name="BtnClearSearch" Content="Clear" Height="32" Margin="8,0,0,0" IsEnabled="False" ToolTip="Empty the search box"/>
          </StackPanel>
          <WrapPanel VerticalAlignment="Center" Margin="0,0,10,0">
            <RadioButton x:Name="PillAll" Style="{StaticResource Pill}" GroupName="Kind" Tag="" IsChecked="True" Content="All"/>
            <RadioButton x:Name="PillDecade" Style="{StaticResource Pill}" GroupName="Kind" Tag="Decade" Content="Decades"/>
            <RadioButton x:Name="PillGenre" Style="{StaticResource Pill}" GroupName="Kind" Tag="Genre" Content="Genres"/>
            <RadioButton x:Name="PillArtist" Style="{StaticResource Pill}" GroupName="Kind" Tag="Artist" Content="Artists"/>
            <RadioButton x:Name="PillMix" Style="{StaticResource Pill}" GroupName="Kind" Tag="Mix" Content="Mixes"/>
            <RadioButton x:Name="PillGroup" Style="{StaticResource Pill}" GroupName="Kind" Tag="Group" Content="Groups"/>
            <RadioButton x:Name="PillShuffle" Style="{StaticResource Pill}" GroupName="Kind" Tag="Shuffle" Content="Shuffles"/>
            <RadioButton x:Name="PillImported" Style="{StaticResource Pill}" GroupName="Kind" Tag="Imported" Content="Imported"/>
            <RadioButton x:Name="PillMine" Style="{StaticResource Pill}" GroupName="Kind" Tag="Mine" Content="My playlists"/>
          </WrapPanel>
        </DockPanel>
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="8" Padding="6">
          <Grid>
            <TextBlock x:Name="TxtEmpty" Foreground="{Soft}" FontSize="14" TextWrapping="Wrap" TextAlignment="Center" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="40"/>
            <ListBox x:Name="LstPlans" BorderThickness="0" Background="Transparent" ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                     VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling">
              <ListBox.ItemTemplate><DataTemplate>
                <DockPanel>
                  <StackPanel DockPanel.Dock="Right" VerticalAlignment="Center" Margin="12,0,4,0">
                    <TextBlock Text="{Binding Info}" HorizontalAlignment="Right"/>
                    <TextBlock Text="{Binding State}" HorizontalAlignment="Right" FontSize="12" Foreground="{Soft}"/>
                  </StackPanel>
                  <StackPanel>
                    <TextBlock Text="{Binding Name}" FontWeight="SemiBold" FontSize="14" TextTrimming="CharacterEllipsis"/>
                    <TextBlock Text="{Binding Where}" Foreground="{Soft}" FontSize="12" TextTrimming="CharacterEllipsis" Margin="0,1,0,0"/>
                  </StackPanel>
                </DockPanel>
              </DataTemplate></ListBox.ItemTemplate>
            </ListBox>
          </Grid>
        </Border>
      </DockPanel>
    </Grid>
  </DockPanel>
</Window>
'@.Replace('STYLES', $script:Styles)

$script:Songs = $null      # what the last Read music found
$script:Imports = @()      # playlists you imported (read at the start)
$script:Mine = @()         # playlists you made yourself (read at the start)
$script:Zoom = 1.0         # how much larger the windows are drawn on a big screen
$script:Plan  = $null      # the playlists that would be made from it
$script:Missing = $null    # songs with no year, genre or artist

function Set-Status([string]$Text, [string]$Tone = 'Soft', [scriptblock]$OnClick) {
    $ui = $script:UI
    $ui.TxtStatus.Text = $Text
    $ui.TxtStatus.Foreground = Get-Brush $Tone
    $script:StatusClick = $OnClick
    $ui.TxtStatus.Cursor = if ($OnClick) { [Windows.Input.Cursors]::Hand } else { $null }
    # Assigned directly: an if-expression would unroll the decoration collection.
    if ($OnClick) { $ui.TxtStatus.TextDecorations = [Windows.TextDecorations]::Underline } else { $ui.TxtStatus.TextDecorations = $null }
}

function Invoke-Safely([scriptblock]$Action) {
    try { & $Action }
    catch { Write-AppLog "Error: $($_.Exception.Message)"; [void](Show-AppMessage "Something went wrong:`n$($_.Exception.Message)`n`nDetails are in $script:LogPath") }
}

function Update-Render {
    <# Lets the window repaint (the status line) before a long job on this thread. #>
    $script:Window.Dispatcher.Invoke([Action] {}, [Windows.Threading.DispatcherPriority]::Background)
}

# ---------------------------------------------------------------------------
#  Folders and options
# ---------------------------------------------------------------------------
function Show-Folders {
    $ui = $script:UI
    $ui.LstFolders.Items.Clear()
    foreach ($f in $script:Settings.Folders) {
        $t = New-Object Windows.Controls.TextBlock
        $t.Text = $f; $t.TextTrimming = 'CharacterEllipsis'; $t.ToolTip = $f
        $item = New-Object Windows.Controls.ListBoxItem
        $item.Content = $t; $item.Tag = $f
        [void]$ui.LstFolders.Items.Add($item)
    }
    $ui.TxtNoFolders.Visibility = if ($script:Settings.Folders.Count) { 'Collapsed' } else { 'Visible' }
    $ui.BtnRemove.IsEnabled = $false
}

function Add-MusicFolder {
    $dlg = New-Object HomeTools.FolderDialog
    $dlg.Description = 'Choose a folder of music. Everything under it is read, folders inside folders too.'
    $dlg.ShowNewFolderButton = $false
    if ($dlg.ShowDialog() -ne 'OK') { return }
    $new = $dlg.SelectedPath.TrimEnd('\')
    if ($new.Length -eq 2) { $new += '\' }    # a whole drive, such as D:\
    foreach ($f in $script:Settings.Folders) {
        $a = $f.TrimEnd('\') + '\'; $b = $new.TrimEnd('\') + '\'
        if ($a -eq $b) { Set-Status "$new is already in the list."; return }
        if ($b.StartsWith($a, [StringComparison]::OrdinalIgnoreCase) -or $a.StartsWith($b, [StringComparison]::OrdinalIgnoreCase)) {
            [void](Show-AppMessage "$new and $f are one inside the other, so their songs would be read twice.`n`nKeep just the outer folder, or remove it first and add the inner one.")
            return
        }
    }
    $script:Settings.Folders = @($script:Settings.Folders) + $new
    Save-AppSetting
    Show-Folders
    Clear-Read "Added $new. Press Read music to read it."
}

function Remove-MusicFolder {
    $f = [string]$script:UI.LstFolders.SelectedItem.Tag
    if (-not $f) { return }
    $script:Settings.Folders = @($script:Settings.Folders | Where-Object { $_ -ne $f })
    Save-AppSetting
    Show-Folders
    Clear-Read "Removed $f from the list (nothing on the disk was changed). Press Read music to read the rest."
}

function Clear-Read([string]$Message) {
    <# The folders changed, so what was read no longer matches them. #>
    $script:Songs = $null; $script:Plan = $null; $script:Missing = $null
    Show-Plan
    Set-Status $Message
}

function Get-Options {
    $s = $script:Settings
    $o = New-Object PmOptions
    $o.Decades = $s.Decades; $o.Genres = $s.Genres; $o.Artists = $s.Artists; $o.Mixes = $s.Mixes
    $o.Groups = $s.Groups; $o.Shuffles = $s.Shuffles; $o.GroupText = [string]$s.GroupText; $o.Skip = [string]$s.SkipGenres; $o.ShuffleSizes = [string]$s.ShuffleSizes
    $o.Min = [Math]::Max(1, [int]$s.MinSongs)
    $o.Order = $s.Order; $o.AlbumArtist = ($s.ArtistFrom -eq 'AlbumArtist'); $o.Ext = $s.FileType
    $o.Each = ($s.SaveTo -ne 'One'); $o.SubFolder = $s.SubFolder; $o.OneFolder = [string]$s.OneFolder
    if (-not $o.Each -and -not $o.OneFolder) { $o.OneFolder = $script:NotChosen }   # asked for when saving
    $o.Roots = [string[]]@($s.Folders)
    return $o
}

function Select-ComboTag($Combo, [string]$Tag) {
    $pick = @($Combo.Items | Where-Object { $_.Tag -eq $Tag }) | Select-Object -First 1
    $Combo.SelectedItem = if ($pick) { $pick } else { $Combo.Items[0] }
}

function Show-Options {
    <# Puts the saved settings into the controls (before their change events are wired up). #>
    $ui = $script:UI; $s = $script:Settings
    $ui.ChkDecades.IsChecked = $s.Decades; $ui.ChkGenres.IsChecked = $s.Genres
    $ui.ChkArtists.IsChecked = $s.Artists; $ui.ChkMixes.IsChecked = $s.Mixes
    $ui.TxtMin.Text = [string]$s.MinSongs
    $ui.ChkGroups.IsChecked = $s.Groups; $ui.ChkShuffles.IsChecked = $s.Shuffles
    $ui.TxtShuffles.Text = [string]$s.ShuffleSizes; $ui.TxtSkip.Text = [string]$s.SkipGenres
    Select-ComboTag $ui.CmbOrder $s.Order
    Select-ComboTag $ui.CmbArtist $s.ArtistFrom
    Select-ComboTag $ui.CmbPaths $s.Paths
    Select-ComboTag $ui.CmbType $s.FileType
    Select-ComboTag $ui.CmbSave $s.SaveTo
    $ui.TxtSub.Text = $s.SubFolder
    Show-OneFolder
    Show-SavePanel
}

$script:NotChosen = '(not chosen yet)'

function Show-OneFolder {
    $script:UI.TxtOne.Text = if ($script:Settings.OneFolder) { $script:Settings.OneFolder } else { "Not chosen yet: you'll be asked when you save" }
}

function Select-PlaylistFolder {
    <# Asks where the playlists go; $true when a folder was picked. #>
    $dlg = New-Object HomeTools.FolderDialog
    $dlg.Description = 'Choose the folder to save the playlists in. A new, empty folder (such as Playlists) keeps them tidy.'
    if ($script:Settings.OneFolder) { $dlg.SelectedPath = $script:Settings.OneFolder }
    if ($dlg.ShowDialog() -ne 'OK') { return $false }
    $script:Settings.OneFolder = $dlg.SelectedPath
    Save-AppSetting
    Show-OneFolder
    Update-Plan
    Set-Status "Playlists will be saved in $($dlg.SelectedPath)."
    return $true
}

function Show-SavePanel {
    $each = $script:Settings.SaveTo -ne 'One'
    $script:UI.PanelSub.Visibility = if ($each) { 'Visible' } else { 'Collapsed' }
    $script:UI.PanelOne.Visibility = if ($each) { 'Collapsed' } else { 'Visible' }
}

function Read-Options {
    <# The controls back into the settings, then the list is worked out again. #>
    $ui = $script:UI; $s = $script:Settings
    $s.Decades = [bool]$ui.ChkDecades.IsChecked; $s.Genres = [bool]$ui.ChkGenres.IsChecked
    $s.Artists = [bool]$ui.ChkArtists.IsChecked; $s.Mixes = [bool]$ui.ChkMixes.IsChecked
    $n = 0
    if ([int]::TryParse($ui.TxtMin.Text.Trim(), [ref]$n) -and $n -ge 1) { $s.MinSongs = $n }
    $s.Groups = [bool]$ui.ChkGroups.IsChecked; $s.Shuffles = [bool]$ui.ChkShuffles.IsChecked
    $s.ShuffleSizes = $ui.TxtShuffles.Text.Trim(); $s.SkipGenres = $ui.TxtSkip.Text.Trim()
    $s.Order = [string]$ui.CmbOrder.SelectedItem.Tag
    $s.ArtistFrom = [string]$ui.CmbArtist.SelectedItem.Tag
    $s.Paths = [string]$ui.CmbPaths.SelectedItem.Tag
    $s.FileType = [string]$ui.CmbType.SelectedItem.Tag
    $s.SaveTo = [string]$ui.CmbSave.SelectedItem.Tag
    $sub = ($ui.TxtSub.Text.Trim() -replace '[\\/:*?"<>|]', '').Trim('.', ' ')
    if ($sub) { $s.SubFolder = $sub }
    Save-AppSetting
    Show-SavePanel
    Update-Plan
}

# ---------------------------------------------------------------------------
#  The list of playlists
# ---------------------------------------------------------------------------
function Update-Plan {
    <# Works out the playlists from the songs read and the options, and which are new or changed. #>
    if ($null -eq $script:Songs) { $script:Plan = $null; Show-Plan; return }
    $o = Get-Options
    $script:Plan = [PmBuild]::Make($script:Songs, $o)
    if (@($script:Imports).Count) {
        $byPath = [PmBuild]::PathIndex($script:Songs)
        foreach ($imp in $script:Imports) { [PmBuild]::AddImported($script:Plan, $byPath, $o, [string]$imp.Name, [string[]]@($imp.Paths), @($imp.NotFound).Count) }
    }
    if (@($script:Mine).Count) {
        $byPath = [PmBuild]::PathIndex($script:Songs)
        foreach ($m in $script:Mine) { [PmBuild]::AddList($script:Plan, $byPath, $o, [string]$m.Name, [string[]]@($m.Paths), 0, 'Mine') }
    }
    Update-State
    Show-Plan
}

function Update-State {
    <# New, Changed or Up to date for each playlist, and "Kept" for one you chose to keep. #>
    [PmWrite]::Check($script:Plan, $script:Settings.Paths)
    $kept = Get-NameSet $script:KeptPath
    $made = Get-NameSet $script:MadePath
    foreach ($l in $script:Plan) { if ($kept.Contains($l.File) -and -not $made.Contains($l.File) -and (Test-Path -LiteralPath $l.File)) { $l.State = 'Kept (not made here)' } }
}

function Show-Plan {
    $ui = $script:UI
    $plan = $script:Plan
    # One pass for the counts (a big collection can make thousands of artist playlists).
    $count = @{ '' = 0; Decade = 0; Genre = 0; Artist = 0; Mix = 0; Group = 0; Shuffle = 0; Imported = 0; Mine = 0; New = 0; Changed = 0; 'Up to date' = 0; Kept = 0 }
    if ($null -ne $plan) {
        foreach ($l in $plan) {
            $count[''] += 1; $count[$l.Kind] += 1
            if ($l.State -like 'Kept*') { $count.Kept += 1 } elseif ($count.ContainsKey($l.State)) { $count[$l.State] += 1 }
        }
    }
    # A pill for each kind that is ticked; a hidden pill that was picked goes back to All.
    $kinds = @{ '' = 'All'; Decade = 'Decades'; Genre = 'Genres'; Artist = 'Artists'; Mix = 'Mixes'; Group = 'Groups'; Shuffle = 'Shuffles'; Imported = 'Imported'; Mine = 'My playlists' }
    $ticked = @{ '' = $true; Decade = $script:Settings.Decades; Genre = $script:Settings.Genres; Artist = $script:Settings.Artists; Mix = $script:Settings.Mixes
                 Group = $script:Settings.Groups; Shuffle = $script:Settings.Shuffles
                 Imported = ($count.Imported -gt 0 -or @($script:Imports).Count -gt 0); Mine = ($count.Mine -gt 0 -or @($script:Mine).Count -gt 0) }
    foreach ($p in 'PillAll', 'PillDecade', 'PillGenre', 'PillArtist', 'PillMix', 'PillGroup', 'PillShuffle', 'PillImported', 'PillMine') {
        $k = [string]$ui[$p].Tag
        $ui[$p].Content = if ($null -ne $plan) { "$($kinds[$k])  $($count[$k])" } else { $kinds[$k] }
        $ui[$p].Visibility = if ($ticked[$k]) { 'Visible' } else { 'Collapsed' }
        if (-not $ticked[$k] -and $ui[$p].IsChecked) { $ui.PillAll.IsChecked = $true }
    }
    $ui.BtnSave.IsEnabled = ($null -ne $plan -and $plan.Count -gt 0)
    $ui.BtnOpen.IsEnabled = [bool](Get-PlaylistFolder)
    if ($null -eq $plan) {
        $ui.LstPlans.ItemsSource = $null
        $ui.TxtSummary.Text = ''
        $ui.TxtEmpty.Visibility = 'Visible'
        $ui.TxtEmpty.Text = if (-not $script:Settings.Folders.Count) { 'Add your music folders on the left, then press Read music.' }
                            else { 'Press Read music to see the playlists your songs make.' }
        return
    }
    $new = $count.New; $chg = $count.Changed; $ok = $count['Up to date']; $kp = $count.Kept
    $bits = @(); if ($new) { $bits += "$new new" }; if ($chg) { $bits += "$chg changed" }; if ($ok) { $bits += "$ok up to date" }; if ($kp) { $bits += "$kp kept" }
    $ui.TxtSummary.Text = "$('{0:N0}' -f $plan.Count) playlist$(if ($plan.Count -ne 1) { 's' }) from $('{0:N0}' -f $script:Songs.Count) songs" + $(if ($bits) { ':  ' + ($bits -join ', ') } else { '' })

    $kind = [string](@('PillAll', 'PillDecade', 'PillGenre', 'PillArtist', 'PillMix', 'PillGroup', 'PillShuffle', 'PillImported', 'PillMine' | Where-Object { $ui[$_].IsChecked } | ForEach-Object { $ui[$_].Tag }) | Select-Object -First 1)
    $find = $ui.TxtSearch.Text.Trim()
    $shown = New-Object 'System.Collections.Generic.List[PmList]'
    foreach ($l in $plan) {
        if ($kind -and $l.Kind -ne $kind) { continue }
        if ($find -and $l.Name.IndexOf($find, [StringComparison]::CurrentCultureIgnoreCase) -lt 0) { continue }
        $shown.Add($l)
    }
    $ui.LstPlans.ItemsSource = $shown
    $ui.TxtEmpty.Visibility = if ($shown.Count) { 'Collapsed' } else { 'Visible' }
    $ui.TxtEmpty.Text = if ($plan.Count -eq 0) { "No playlist has at least $($script:Settings.MinSongs) songs. Lower ""Fewest songs in a playlist"" or tick more kinds on the left." }
                        elseif ($find) { "No playlist matches ""$find""." } else { 'None of this kind.' }
}

function Get-PlaylistFolder {
    <# The folder Open playlists folder opens: the selected playlist's, or the first one that exists. #>
    $sel = $script:UI.LstPlans.SelectedItem
    if ($sel -and $sel.Folder -ne $script:NotChosen -and (Test-Path -LiteralPath $sel.Folder)) { return $sel.Folder }
    $s = $script:Settings
    $cands = if ($s.SaveTo -eq 'One') { @($s.OneFolder) } else { @($s.Folders | ForEach-Object { Join-Path $_ $s.SubFolder }) }
    return @($cands | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) | Select-Object -First 1
}

# ---------------------------------------------------------------------------
#  Reading the music
# ---------------------------------------------------------------------------
function Start-Read {
    if ([PmScan]::Busy) { [PmScan]::Cancel = $true; Set-Status 'Stopping...'; return }
    $folders = @($script:Settings.Folders)
    if (-not $folders.Count) { Set-Status 'Add a music folder first (Add folder... on the left).' 'Warn'; return }
    $gone = @($folders | Where-Object { -not (Test-Path -LiteralPath $_) })
    if ($gone.Count -eq $folders.Count) { Set-Status "Can't reach $($gone -join ', '). Is the drive or NAS connected?" 'Bad'; return }
    $script:ReadStarted = Get-Date
    [PmScan]::Start([string[]]$folders, $script:CachePath)
    $ui = $script:UI
    $ui.BtnRead.Content = 'Stop'
    $ui.BtnSave.IsEnabled = $false
    $ui.Progress.Visibility = 'Visible'; $ui.Progress.IsIndeterminate = $true
    Set-Status 'Finding your MP3s...'
    Write-AppLog "Read started: $($folders -join '; ')"
}

function Update-Read {
    if (-not $script:ReadStarted) { return }
    $ui = $script:UI
    $now = [string][PmScan]::Now
    if ($now.Length -gt 80) { $now = '...' + $now.Substring($now.Length - 77) }
    if ([PmScan]::Busy) {
        if ([PmScan]::Phase -eq 'Finding') { Set-Status ('Finding your MP3s: {0:N0} so far  ·  {1}' -f [PmScan]::Found, $now) }
        else {
            $ui.Progress.IsIndeterminate = $false
            $ui.Progress.Maximum = [Math]::Max(1, [PmScan]::Found); $ui.Progress.Value = [PmScan]::Done
            Set-Status ('Reading tags: {0:N0} of {1:N0} songs  ·  {2}' -f [PmScan]::Done, [PmScan]::Found, $now)
        }
        return
    }
    $secs = [int]((Get-Date) - $script:ReadStarted).TotalSeconds
    $script:ReadStarted = $null
    $ui.BtnRead.Content = 'Read music'
    $ui.Progress.Visibility = 'Hidden'
    if ([PmScan]::Failure) { Set-Status "Couldn't read the music: $([PmScan]::Failure)" 'Bad'; Write-AppLog "Read failed: $([PmScan]::Failure)"; Show-Plan; return }
    if ([PmScan]::Cancel -or $null -eq [PmScan]::Songs) { Set-Status 'Stopped. Press Read music to start again.'; Show-Plan; return }

    $script:Songs = [PmScan]::Songs
    Update-Plan
    $songs = $script:Songs
    $time = if ($secs -ge 90) { "$([Math]::Round($secs / 60)) min" } elseif ($secs -ge 1) { "$secs s" } else { 'under a second' }
    $msg = 'Read {0:N0} songs in {1}' -f $songs.Count, $time
    if ([PmScan]::FromCache) { $msg += ' ({0:N0} unchanged since last time)' -f [PmScan]::FromCache }
    $msg += '.'
    $script:Missing = New-Object 'System.Collections.Generic.List[PmSong]'
    $noYear = 0; $noGenre = 0; $noArtist = 0
    foreach ($s in $songs) {
        $y = -not [PmBuild]::DecadeOf($s.Year); $g = -not $s.Genre; $a = -not $s.Artist
        if ($y) { $noYear++ }; if ($g) { $noGenre++ }; if ($a) { $noArtist++ }
        if ($y -or $g -or $a) { $script:Missing.Add($s) }
    }
    $bits = @(); if ($noYear) { $bits += "$('{0:N0}' -f $noYear) no year" }; if ($noGenre) { $bits += "$('{0:N0}' -f $noGenre) no genre" }; if ($noArtist) { $bits += "$('{0:N0}' -f $noArtist) no artist" }
    $problems = @([PmScan]::Problems)
    $tone = 'Soft'; $click = $null
    if ($bits) {
        $msg += " Missing tags: $($bits -join ', '). Click to see them."
        $tone = 'Warn'
        $click = { Show-SongList 'Songs missing tags' "$('{0:N0}' -f $script:Missing.Count) songs are missing a year, genre or artist, so they are left out of those playlists" $script:Missing }
    }
    if ($problems.Count) {
        $msg += " $($problems.Count) file$(if ($problems.Count -ne 1) { 's or folders' } else { ' or folder' }) couldn't be read$(if (-not $bits) { ': click for the list' })."
        $tone = 'Warn'
        if (-not $click) { $click = { [void](Show-AppMessage ("These couldn't be read:`n`n" + ((@([PmScan]::Problems) | Select-Object -First 25) -join "`n")) -Title 'Not read') } }
        Write-AppLog ("Not read: " + ($problems -join ' | '))
    }
    Set-Status $msg $tone $click
    Write-AppLog "$msg Playlists: $(@($script:Plan).Count)."
}

# ---------------------------------------------------------------------------
#  Saving the playlists
# ---------------------------------------------------------------------------
function Get-NameSet([string]$Path) {
    <# The playlist files listed in made.txt or kept.txt. #>
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $Path) {
        foreach ($l in [IO.File]::ReadAllLines($Path)) { if ($l.Trim()) { [void]$set.Add($l.Trim()) } }
    }
    return , $set
}

function Save-NameSet([string]$Path, $Set) {
    try { [IO.File]::WriteAllLines($Path, [string[]]@($Set)) } catch { Write-AppLog "$(Split-Path -Leaf $Path) couldn't be saved: $($_.Exception.Message)" }
}

function Save-Playlists {
    if (-not $script:Plan -or -not $script:Plan.Count) { return }
    # The first save asks where the playlists go.
    if ($script:Settings.SaveTo -eq 'One' -and -not $script:Settings.OneFolder) {
        if (-not (Select-PlaylistFolder)) { Set-Status 'Not saved: choose a folder for the playlists first.' 'Warn'; return }
    }
    $plan = $script:Plan
    if (-not $plan -or -not $plan.Count) { return }
    $style = $script:Settings.Paths
    $made = Get-NameSet $script:MadePath
    $kept = Get-NameSet $script:KeptPath
    $skip = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    # Playlists already there with the same name that this app didn't make: ask first, once.
    # Ones you chose to keep before are left alone without asking again.
    $others = @($plan | Where-Object { -not $made.Contains($_.File) -and (Test-Path -LiteralPath $_.File) })
    foreach ($t in $others) { if ($kept.Contains($t.File)) { [void]$skip.Add($t.File) } }
    $theirs = @($others | Where-Object { -not $kept.Contains($_.File) })
    if ($theirs.Count) {
        $names = ($theirs | Select-Object -First 5 | ForEach-Object { '  ' + [IO.Path]::GetFileName($_.File) }) -join "`n"
        $more = if ($theirs.Count -gt 5) { "`n  ... and $($theirs.Count - 5) more" } else { '' }
        $replace = Show-AppMessage "$($theirs.Count) playlist$(if ($theirs.Count -ne 1) { 's' }) with the same name already exist$(if ($theirs.Count -eq 1) { 's' }), made by something else:`n`n$names$more`n`nReplace $(if ($theirs.Count -eq 1) { 'it with the one' } else { 'them with the ones' }) Playlist Maker makes?" -Title 'Replace playlists?' -YesText 'Replace' -NoText 'Keep those'
        foreach ($t in $theirs) { if ($replace) { [void]$kept.Remove($t.File) } else { [void]$skip.Add($t.File); [void]$kept.Add($t.File) } }
        Save-NameSet $script:KeptPath $kept
    }

    Set-Status 'Saving playlists...'; Update-Render
    $new = 0; $changed = 0; $same = 0; $failed = 0
    $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($l in $plan) {
        if ($skip.Contains($l.File)) { continue }
        try {
            switch ([PmWrite]::Save($l, $style)) { 0 { $same++ } 1 { $new++ } 2 { $changed++ } }
            [void]$wanted.Add($l.File)
        } catch { $failed++; Write-AppLog "Couldn't save $($l.File): $($_.Exception.Message)" }
    }

    # Ones made before that aren't wanted now go to the Recycle Bin.
    $binned = 0
    foreach ($old in $made) {
        if ($wanted.Contains($old) -or -not (Test-Path -LiteralPath $old)) { continue }
        if ([IO.Path]::GetExtension($old) -notin '.m3u', '.m3u8') { continue }
        try {
            [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($old, 'OnlyErrorDialogs', 'SendToRecycleBin')
            $binned++
        } catch { [void]$wanted.Add($old); Write-AppLog "Couldn't recycle $($old): $($_.Exception.Message)" }
    }
    Save-NameSet $script:MadePath $wanted

    Update-State
    Show-Plan
    $bits = @()
    if ($new) { $bits += "$new new" }; if ($changed) { $bits += "$changed updated" }; if ($same) { $bits += "$same already up to date" }
    $msg = "Saved playlists: $($bits -join ', ')."
    if ($skip.Count) { $msg += " Kept $($skip.Count) with the same name that something else made." }
    if ($binned) { $msg += " $binned old one$(if ($binned -ne 1) { 's' }) no longer wanted went to the Recycle Bin." }
    if ($failed) { $msg += " $failed couldn't be saved (see the log)." }
    Set-Status $msg $(if ($failed) { 'Bad' } else { 'Good' })
    Write-AppLog $msg

    # Then the music servers that are switched on get the same playlists.
    if ($script:Settings.GonicOn -or $script:Settings.SubsonicOn -or $script:Settings.JellyOn -or $script:Settings.PlexOn) {
        $script:UI.BtnSave.IsEnabled = $false     # not pressed again while the servers are busy
        try { $sent = Send-ToServers @($plan | Where-Object { -not $skip.Contains($_.File) }) } finally { $script:UI.BtnSave.IsEnabled = $true }
        if ($sent.Text) { Set-Status "$msg $($sent.Text)" $(if ($failed -or $sent.Bad) { 'Bad' } elseif ($sent.Warn) { 'Warn' } else { 'Good' }) }
    }
}

# ---------------------------------------------------------------------------
#  Music servers: Gonic (playlist files in its playlists folder), Jellyfin and
#  Plex (through their web APIs). Only playlists sent from here are changed or
#  removed on a server; servers.json remembers which ones they are.
# ---------------------------------------------------------------------------
function Protect-Secret([string]$Text) {
    <# Encrypted for this Windows user (DPAPI), so a key isn't kept as plain text in settings.json. #>
    if (-not $Text) { return '' }
    try {
        Add-Type -AssemblyName System.Security
        $b = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Text), $null, 'CurrentUser')
        return 'dpapi:' + [Convert]::ToBase64String($b)
    } catch { Write-AppLog "A music server key couldn't be encrypted: $($_.Exception.Message)"; return '' }
}

function Unprotect-Secret([string]$Text) {
    if (-not $Text) { return '' }
    if (-not $Text.StartsWith('dpapi:')) { return $Text }
    try {
        Add-Type -AssemblyName System.Security
        return [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Text.Substring(6)), $null, 'CurrentUser'))
    } catch { Write-AppLog "A music server key couldn't be read (set it again in Music servers): $($_.Exception.Message)"; return '' }
}

function Get-ServerMap([string]$Text) {
    <# "Folder on this PC = folder as the server sees it" lines, longest first so the closest one wins. #>
    $map = @()
    foreach ($line in ($Text -split "`r?`n")) {
        $i = $line.IndexOf('=')
        if ($i -lt 1) { continue }
        $from = $line.Substring(0, $i).Trim().TrimEnd('\', '/'); $to = $line.Substring($i + 1).Trim().TrimEnd('/', '\')
        if ($from -and $to) { $map += [pscustomobject]@{ From = $from; To = $to } }
    }
    return , @($map | Sort-Object { $_.From.Length } -Descending)     # the comma keeps a one-line list a list
}

function Convert-ServerPath([string]$Path, $Map) {
    <# A song's path as the server sees it, or $null when it isn't under any folder in the list. #>
    foreach ($m in $Map) {
        if ($Path.Length -gt $m.From.Length -and $Path.StartsWith($m.From, [StringComparison]::OrdinalIgnoreCase) -and $Path[$m.From.Length] -in '\', '/') {
            $rest = $Path.Substring($m.From.Length + 1)
            if ($m.To.StartsWith('/')) { $rest = $rest.Replace('\', '/'); return "$($m.To)/$rest" }
            return "$($m.To)\$rest"
        }
    }
    return $null
}

function Get-ServerState {
    $st = @{ Gonic = @{}; Subsonic = @{}; Jellyfin = @{}; Plex = @{} }
    if (Test-Path -LiteralPath $script:ServersPath) {
        try {
            $j = Get-Content -LiteralPath $script:ServersPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($srv in 'Gonic', 'Subsonic', 'Jellyfin', 'Plex') {
                if ($j.$srv) { foreach ($p in $j.$srv.PSObject.Properties) { $st[$srv][$p.Name] = [pscustomobject]@{ Id = [string]$p.Value.Id; Hash = [string]$p.Value.Hash } } }
            }
        } catch { Write-AppLog "servers.json couldn't be read: $($_.Exception.Message)" }
    }
    return $st
}

function Save-ServerState($State) {
    try { ConvertTo-Json -InputObject $State -Depth 5 | Set-Content -LiteralPath $script:ServersPath -Encoding UTF8 }
    catch { Write-AppLog "servers.json couldn't be saved: $($_.Exception.Message)" }
}

function Get-TextHash([string]$Text) {
    $md5 = [Security.Cryptography.MD5]::Create()
    try { return [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '') } finally { $md5.Dispose() }
}

function Get-ServerLists($Lists, $Map) {
    <# The playlists of the kinds chosen for the servers, each with its songs as the server sees them.
       Names are the playlist file names; the same name twice (one per music folder) gets the folder added. #>
    $kinds = @([PmBuild]::SplitList([string]$script:Settings.ServerKinds))
    $out = New-Object 'System.Collections.Generic.List[object]'
    $names = @{}
    $unmapped = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($l in $Lists) {
        if ($kinds -notcontains $l.Kind) { continue }
        $paths = New-Object 'System.Collections.Generic.List[string]'
        foreach ($song in $l.Songs) { $sp = Convert-ServerPath $song.Path $Map; if ($sp) { $paths.Add($sp) } else { [void]$unmapped.Add($song.Path) } }
        if (-not $paths.Count) { continue }
        $name = [IO.Path]::GetFileNameWithoutExtension($l.File)
        if ($names.ContainsKey($name)) { $name = "$name ($(Split-Path -Leaf (Split-Path -Parent $l.Folder)))" }
        $names[$name] = $true
        $out.Add([pscustomobject]@{ Name = $name; Paths = $paths })
    }
    return [pscustomobject]@{ Lists = $out; Unmapped = $unmapped.Count }
}

function Send-ToServers($Lists) {
    <# Sends the saved playlists to each music server that is switched on. Returns the status text. #>
    $s = $script:Settings
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $state = Get-ServerState
    $parts = @(); $bad = $false; $warn = $false
    foreach ($srv in @(@{ N = 'Gonic'; On = $s.GonicOn; Paths = $s.GonicPaths }, @{ N = 'Subsonic'; On = $s.SubsonicOn; Paths = $s.SubsonicPaths }, @{ N = 'Jellyfin'; On = $s.JellyOn; Paths = $s.JellyPaths }, @{ N = 'Plex'; On = $s.PlexOn; Paths = $s.PlexPaths })) {
        if (-not $srv.On) { continue }
        Set-Status "Sending playlists to $($srv.N)..."; Update-Render
        try {
            $map = Get-ServerMap $srv.Paths
            if (-not @($map).Count) { throw 'no music folders are set for it (Music servers, Set up...)' }
            $want = Get-ServerLists $Lists $map
            $r = switch ($srv.N) { 'Gonic' { Sync-Gonic $want.Lists $state.Gonic } 'Subsonic' { Sync-Subsonic $want.Lists $state.Subsonic } 'Jellyfin' { Sync-Jellyfin $want.Lists $state.Jellyfin } 'Plex' { Sync-Plex $want.Lists $state.Plex } }
            $bits = @()
            if ($r.New) { $bits += "$($r.New) new" }; if ($r.Changed) { $bits += "$($r.Changed) updated" }; if ($r.Same) { $bits += "$($r.Same) up to date" }; if ($r.Gone) { $bits += "$($r.Gone) removed" }
            $t = "$($srv.N): $(if ($bits) { $bits -join ', ' } else { 'nothing to send' })"
            $lost = $want.Unmapped + $r.Missing.Count
            if ($lost) { $t += " ($('{0:N0}' -f $lost) song$(if ($lost -ne 1) { 's' }) not on it)"; $warn = $true }
            if ($r.Failed) { $t += ", $($r.Failed) failed (see the log)"; $bad = $true }
            $parts += $t
            Write-AppLog "Sent to $t"
        } catch {
            $parts += "$($srv.N): not sent, $($_.Exception.Message)"
            $bad = $true
            Write-AppLog "Couldn't send to $($srv.N): $($_.Exception.Message)"
        }
        Save-ServerState $state
    }
    return [pscustomobject]@{ Text = $(if ($parts) { ($parts -join '. ') + '.' } else { '' }); Bad = $bad; Warn = $warn }
}

# --- Gonic: an .m3u for each playlist in <playlists folder>\<user number>, read by Gonic on each request.
function Sync-Gonic($Lists, $Done) {
    $s = $script:Settings
    $folder = [string]$s.GonicFolder
    if (-not $folder) { throw 'its playlists folder is not set' }
    if (-not (Test-Path -LiteralPath $folder)) { throw "can't reach $folder" }
    $user = [string]$s.GonicUser; if ($user -notmatch '^\d+$') { $user = '1' }
    $head = { param($name) "#GONIC-NAME:`"$($name.Replace('\', '\\').Replace('"', '\"'))`"`n#GONIC-COMMENT:`"Made by Playlist Maker`"`n#GONIC-IS-PUBLIC:`"false`"`n" }
    return Sync-PlaylistFolder $Lists $Done (Join-Path $folder $user) 'Gonic' $head
}

# --- Subsonic (and Airsonic and the like): an .m3u for each playlist in its playlists folder, imported by it on its own.
function Sync-Subsonic($Lists, $Done) {
    $folder = [string]$script:Settings.SubsonicFolder
    if (-not $folder) { throw 'its playlists folder is not set' }
    if (-not (Test-Path -LiteralPath $folder)) { throw "can't reach $folder" }
    return Sync-PlaylistFolder $Lists $Done $folder 'Subsonic' { param($name) "#EXTM3U`n" }
}

function Sync-PlaylistFolder($Lists, $Done, [string]$Dir, [string]$Server, [scriptblock]$Head) {
    <# Writes each playlist to <Dir>\<name>.m3u (UTF-8, server paths), and recycles the ones sent before that aren't wanted now. #>
    $dir = $Dir
    $r = @{ New = 0; Changed = 0; Same = 0; Gone = 0; Failed = 0; Missing = (New-Object 'System.Collections.Generic.HashSet[string]') }
    $keep = @{}
    foreach ($l in $Lists) {
        $file = Join-Path $dir ([PmBuild]::Safe($l.Name) + '.m3u')
        $text = (& $Head $l.Name) + (($l.Paths) -join "`n") + "`n"
        $bytes = (New-Object Text.UTF8Encoding $false).GetBytes($text)
        $keep[$l.Name] = $true
        try {
            $had = Test-Path -LiteralPath $file
            if ($had -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($file)) -eq [Convert]::ToBase64String($bytes)) { $r.Same++ }
            else {
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                [IO.File]::WriteAllBytes($file, $bytes)
                if ($had) { $r.Changed++ } else { $r.New++ }
            }
            $Done[$l.Name] = [pscustomobject]@{ Id = $file; Hash = '' }
        } catch { $r.Failed++; Write-AppLog "$($Server): couldn't write $($file): $($_.Exception.Message)" }
    }
    foreach ($name in @($Done.Keys)) {
        if ($keep.ContainsKey($name)) { continue }
        $old = [string]$Done[$name].Id
        try {
            if ($old -and (Test-Path -LiteralPath $old)) {
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($old, 'OnlyErrorDialogs', 'SendToRecycleBin')
                $r.Gone++
            }
            $Done.Remove($name)
        } catch { Write-AppLog "$($Server): couldn't remove $($old): $($_.Exception.Message)" }
    }
    return $r
}

# --- Jellyfin: songs found by their file path, playlists made through its API (needs an API key).
function Invoke-ServerJson {
    <# A web call whose answer is read as UTF-8 JSON. Windows PowerShell 5.1 reads an answer without a
       charset as Latin-1, which would garble accented file names (Zoë, Café) so they no longer match. #>
    param([string]$Method, [string]$Uri, $Headers, [int]$TimeoutSec = 120, [switch]$UseBasicParsing, [string]$ContentType, $Body)
    $a = @{ Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutSec = $TimeoutSec; UseBasicParsing = $true }
    if ($ContentType) { $a.ContentType = $ContentType }
    if ($null -ne $Body) { $a.Body = $Body }
    $r = Invoke-WebRequest @a
    $text = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
    if (-not $text.Trim()) { return $null }
    return $text | ConvertFrom-Json
}
function Invoke-Jellyfin([string]$Method, [string]$Path, $Body, [string]$Url, [string]$Key) {
    $h = @{ Authorization = "MediaBrowser Client=""Playlist Maker"", Device=""Windows"", DeviceId=""playlist-maker"", Version=""$script:AppVersion"", Token=""$Key""" }
    $a = @{ Method = $Method; Uri = $Url.TrimEnd('/') + $Path; Headers = $h; TimeoutSec = 120; UseBasicParsing = $true }
    if ($null -ne $Body) { $a.ContentType = 'application/json; charset=utf-8'; $a.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 4 -Compress)) }
    return Invoke-ServerJson @a
}

function Connect-Jellyfin([string]$Url, [string]$Key, [string]$UserName) {
    <# The user the playlists belong to, and every song on the server by its path. #>
    if (-not $Url -or -not $Key) { throw 'its address or API key is not set' }
    $users = @(Invoke-Jellyfin GET '/Users' $null $Url $Key)
    $u = if ($UserName) { $users | Where-Object { $_.Name -eq $UserName } | Select-Object -First 1 } else { $users | Where-Object { $_.Policy.IsAdministrator } | Select-Object -First 1 }
    if (-not $u) { $u = $users | Select-Object -First 1 }
    if (-not $u) { throw "no user$(if ($UserName) { " called $UserName" }) on the server" }
    $songs = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    $start = 0
    do {
        $page = Invoke-Jellyfin GET "/Items?userId=$($u.Id)&Recursive=true&IncludeItemTypes=Audio&Fields=Path&EnableImages=false&EnableUserData=false&StartIndex=$start&Limit=1000" $null $Url $Key
        foreach ($i in @($page.Items)) { if ($i.Path) { $songs[[string]$i.Path] = [string]$i.Id } }
        $start += 1000
    } while ($start -lt [int]$page.TotalRecordCount)
    $lists = @{}
    foreach ($i in @((Invoke-Jellyfin GET "/Items?userId=$($u.Id)&Recursive=true&IncludeItemTypes=Playlist&EnableImages=false" $null $Url $Key).Items)) { $lists[[string]$i.Id] = $true }
    return [pscustomobject]@{ UserId = [string]$u.Id; UserName = [string]$u.Name; Songs = $songs; Playlists = $lists }
}

function Sync-Jellyfin($Lists, $Done) {
    $s = $script:Settings; $key = Unprotect-Secret $s.JellyKey
    $c = Connect-Jellyfin $s.JellyUrl $key $s.JellyUser
    $r = @{ New = 0; Changed = 0; Same = 0; Gone = 0; Failed = 0; Missing = (New-Object 'System.Collections.Generic.HashSet[string]') }
    $keep = @{}
    foreach ($l in $Lists) {
        $ids = @(foreach ($p in $l.Paths) { $id = $null; if ($c.Songs.TryGetValue($p, [ref]$id)) { $id } else { [void]$r.Missing.Add($p) } })
        if (-not $ids.Count) { continue }
        $keep[$l.Name] = $true
        $hash = Get-TextHash ($ids -join ',')
        $old = $Done[$l.Name]
        if ($old -and $old.Hash -eq $hash -and $c.Playlists.ContainsKey($old.Id)) { $r.Same++; continue }
        try {
            if ($old -and $c.Playlists.ContainsKey($old.Id)) { [void](Invoke-Jellyfin DELETE "/Items/$($old.Id)" $null $s.JellyUrl $key) }
            $made = Invoke-Jellyfin POST '/Playlists' @{ Name = $l.Name; Ids = $ids; UserId = $c.UserId; MediaType = 'Audio' } $s.JellyUrl $key
            $Done[$l.Name] = [pscustomobject]@{ Id = [string]$made.Id; Hash = $hash }
            if ($old) { $r.Changed++ } else { $r.New++ }
        } catch { $r.Failed++; Write-AppLog "Jellyfin: couldn't send $($l.Name): $($_.Exception.Message)" }
    }
    foreach ($name in @($Done.Keys)) {
        if ($keep.ContainsKey($name)) { continue }
        try {
            if ($c.Playlists.ContainsKey($Done[$name].Id)) { [void](Invoke-Jellyfin DELETE "/Items/$($Done[$name].Id)" $null $s.JellyUrl $key); $r.Gone++ }
            $Done.Remove($name)
        } catch { Write-AppLog "Jellyfin: couldn't remove $($name): $($_.Exception.Message)" }
    }
    return $r
}

# --- Plex: songs found by their file path in the music libraries, playlists made through its API (needs a token).
function Invoke-Plex([string]$Method, [string]$Path, [string]$Url, [string]$Token) {
    $h = @{ 'X-Plex-Token' = $Token; Accept = 'application/json'; 'X-Plex-Product' = 'Playlist Maker'; 'X-Plex-Client-Identifier' = 'playlist-maker' }
    return Invoke-ServerJson -Method $Method -Uri ($Url.TrimEnd('/') + $Path) -Headers $h -TimeoutSec 120 -UseBasicParsing
}

function Connect-Plex([string]$Url, [string]$Token, [string]$Library) {
    if (-not $Url -or -not $Token) { throw 'its address or token is not set' }
    $machine = [string](Invoke-Plex GET '/identity' $Url $Token).MediaContainer.machineIdentifier
    $libs = @((Invoke-Plex GET '/library/sections' $Url $Token).MediaContainer.Directory | Where-Object { $_.type -eq 'artist' })
    if ($Library) { $libs = @($libs | Where-Object { $_.title -eq $Library }) }
    if (-not $libs.Count) { throw $(if ($Library) { "no music library called $Library" } else { 'no music library on the server' }) }
    $songs = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($lib in $libs) {
        $start = 0
        do {
            $mc = (Invoke-Plex GET "/library/sections/$($lib.key)/all?type=10&X-Plex-Container-Start=$start&X-Plex-Container-Size=1000" $Url $Token).MediaContainer
            foreach ($t in @($mc.Metadata)) { foreach ($m in @($t.Media)) { foreach ($pt in @($m.Part)) { if ($pt.file) { $songs[[string]$pt.file] = [string]$t.ratingKey } } } }
            $start += 1000
        } while ($start -lt [int]$mc.totalSize)
    }
    $lists = @{}
    foreach ($p in @((Invoke-Plex GET '/playlists?playlistType=audio' $Url $Token).MediaContainer.Metadata)) { if ($p) { $lists[[string]$p.ratingKey] = $true } }
    return [pscustomobject]@{ Machine = $machine; Songs = $songs; Playlists = $lists; Libraries = (@($libs | ForEach-Object { $_.title }) -join ', ') }
}

function Sync-Plex($Lists, $Done) {
    $s = $script:Settings; $tok = Unprotect-Secret $s.PlexToken
    $c = Connect-Plex $s.PlexUrl $tok $s.PlexLibrary
    $r = @{ New = 0; Changed = 0; Same = 0; Gone = 0; Failed = 0; Missing = (New-Object 'System.Collections.Generic.HashSet[string]') }
    $keep = @{}
    $uri = { param($keys) [Uri]::EscapeDataString("server://$($c.Machine)/com.plexapp.plugins.library/library/metadata/" + ($keys -join ',')) }
    foreach ($l in $Lists) {
        $ids = @(foreach ($p in $l.Paths) { $id = $null; if ($c.Songs.TryGetValue($p, [ref]$id)) { $id } else { [void]$r.Missing.Add($p) } })
        if (-not $ids.Count) { continue }
        $keep[$l.Name] = $true
        $hash = Get-TextHash ($ids -join ',')
        $old = $Done[$l.Name]
        if ($old -and $old.Hash -eq $hash -and $c.Playlists.ContainsKey($old.Id)) { $r.Same++; continue }
        try {
            if ($old -and $c.Playlists.ContainsKey($old.Id)) { [void](Invoke-Plex DELETE "/playlists/$($old.Id)" $s.PlexUrl $tok) }
            # Made with the first 200 songs, then the rest added 200 at a time (keeps each address a sensible length).
            $made = Invoke-Plex POST "/playlists?type=audio&smart=0&title=$([Uri]::EscapeDataString($l.Name))&uri=$(& $uri $ids[0..([Math]::Min(199, $ids.Count - 1))])" $s.PlexUrl $tok
            $id = [string]@($made.MediaContainer.Metadata)[0].ratingKey
            for ($i = 200; $i -lt $ids.Count; $i += 200) {
                [void](Invoke-Plex PUT "/playlists/$id/items?uri=$(& $uri $ids[$i..([Math]::Min($i + 199, $ids.Count - 1))])" $s.PlexUrl $tok)
            }
            $Done[$l.Name] = [pscustomobject]@{ Id = $id; Hash = $hash }
            if ($old) { $r.Changed++ } else { $r.New++ }
        } catch { $r.Failed++; Write-AppLog "Plex: couldn't send $($l.Name): $($_.Exception.Message)" }
    }
    foreach ($name in @($Done.Keys)) {
        if ($keep.ContainsKey($name)) { continue }
        try {
            if ($c.Playlists.ContainsKey($Done[$name].Id)) { [void](Invoke-Plex DELETE "/playlists/$($Done[$name].Id)" $s.PlexUrl $tok); $r.Gone++ }
            $Done.Remove($name)
        } catch { Write-AppLog "Plex: couldn't remove $($name): $($_.Exception.Message)" }
    }
    return $r
}

function Get-ServerSummary {
    $s = $script:Settings
    $on = @(); if ($s.GonicOn) { $on += 'Gonic' }; if ($s.SubsonicOn) { $on += 'Subsonic' }; if ($s.JellyOn) { $on += 'Jellyfin' }; if ($s.PlexOn) { $on += 'Plex' }
    if ($on) { return "Saves go to $($on -join ', ') too" } else { return 'None (only the playlist files)' }
}

function Test-ServerMatch($Songs, $Map) {
    <# How many of the songs read here the server has, with these folders, and one that wasn't found (to help fix the folders). #>
    if ($null -eq $script:Songs -or -not $script:Songs.Count) { return '' }
    $found = 0; $tried = 0; $miss = $null; $missAs = $null
    foreach ($song in $script:Songs) {
        $sp = Convert-ServerPath $song.Path $Map
        $tried++
        if ($sp -and $Songs.ContainsKey($sp)) { $found++ } elseif (-not $miss) { $miss = $song.Path; $missAs = $sp }
    }
    $t = "`n`nOf the $('{0:N0}' -f $tried) songs read here, $('{0:N0}' -f $found) are on the server."
    if ($found -lt $tried -and $miss) {
        $t += "`n`nOne that isn't:`n$miss"
        $t += if ($missAs) { "`nwhich the server would see as`n$missAs" } else { "`nIt isn't in any of the music folders listed for this server." }
        $sample = @($Songs.Keys | Select-Object -First 1)
        if ($sample) { $t += "`n`nA song the server has, as it sees it:`n$($sample[0])" }
    }
    return $t
}

function Show-ServerSetup {
    $row = {
        param([string]$Label, [string]$Field, [string]$Tip)
        "<DockPanel Margin=""0,8,0,0""><TextBlock Text=""$Label"" Width=""150"" VerticalAlignment=""Center"" Foreground=""{Soft}""/>$Field</DockPanel>"
    }
    $paths = {
        param([string]$Name)
        "<TextBlock Text=""Music folders: each one on this PC, an equals sign, then the same folder as the server sees it"" Foreground=""{Soft}"" TextWrapping=""Wrap"" Margin=""0,10,0,0""/>" +
        "<TextBox x:Name=""$Name"" Height=""86"" Margin=""0,4,0,0"" AcceptsReturn=""True"" TextWrapping=""NoWrap"" VerticalContentAlignment=""Top"" Padding=""8,6"" HorizontalScrollBarVisibility=""Auto""/>"
    }
    $x = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="860" Height="760" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
    <Style TargetType="PasswordBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/><Setter Property="Height" Value="32"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="PasswordBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
  </Window.Resources>
  <DockPanel Margin="20,16,20,14">
    <DockPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
        <Button x:Name="SvSave" Content="Save" Style="{StaticResource Accent}" MinWidth="80"/>
        <Button x:Name="SvCancel" Content="Cancel" MinWidth="80" Margin="0" IsCancel="True"/>
      </StackPanel>
      <TextBlock/>
    </DockPanel>
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
      <StackPanel Margin="0,0,10,0">
        <TextBlock TextWrapping="Wrap" LineHeight="20">Each Save playlists can send the playlists to your music servers as well, so they play in their apps (on a phone too). Only playlists sent from here are ever changed or removed on a server. Songs are matched by their files, so the servers must have the same music, and each server needs to know where your music folders are as it sees them.</TextBlock>
        <TextBlock Text="Send these kinds" Style="{StaticResource Head}"/>
        <WrapPanel x:Name="SvKinds" Margin="0,2,0,0">
          <CheckBox Tag="Decade" Content="Decades" Margin="0,8,18,0"/><CheckBox Tag="Genre" Content="Genres" Margin="0,8,18,0"/>
          <CheckBox Tag="Artist" Content="Artists" Margin="0,8,18,0"/><CheckBox Tag="Mix" Content="Mixes" Margin="0,8,18,0"/>
          <CheckBox Tag="Group" Content="Groups" Margin="0,8,18,0"/><CheckBox Tag="Shuffle" Content="Shuffles" Margin="0,8,18,0"/>
          <CheckBox Tag="Imported" Content="Imported" Margin="0,8,18,0"/><CheckBox Tag="Mine" Content="My playlists" Margin="0,8,18,0"/>
        </WrapPanel>

        <TextBlock Text="Gonic" Style="{StaticResource Head}"/>
        <CheckBox x:Name="SvGonicOn" Content="Send playlists to Gonic (and the phone apps that connect to it)"/>
        $(& $row 'Playlists folder' '<Button x:Name="SvGonicPick" DockPanel.Dock="Right" Content="Choose..." Margin="8,0,0,0"/><TextBox x:Name="SvGonicFolder" Height="32"/>')
        $(& $row 'User number' '<TextBox x:Name="SvGonicUser" Height="32" Width="70" HorizontalAlignment="Left" ToolTip="Whose playlists they are in Gonic. The first user (the admin) is 1."/>')
        $(& $paths 'SvGonicPaths')
        <Button x:Name="SvGonicTest" Content="Check" HorizontalAlignment="Left" Margin="0,8,0,0"/>

        <TextBlock Text="Subsonic" Style="{StaticResource Head}"/>
        <CheckBox x:Name="SvSubOn" Content="Send playlists to Subsonic (or Airsonic, which read playlist files the same way)"/>
        $(& $row 'Playlists folder' '<Button x:Name="SvSubPick" DockPanel.Dock="Right" Content="Choose..." Margin="8,0,0,0"/><TextBox x:Name="SvSubFolder" Height="32" ToolTip="The folder set as Playlists folder in its Settings, General, as this PC sees it"/>')
        $(& $paths 'SvSubPaths')
        <Button x:Name="SvSubTest" Content="Check" HorizontalAlignment="Left" Margin="0,8,0,0"/>

        <TextBlock Text="Jellyfin" Style="{StaticResource Head}"/>
        <CheckBox x:Name="SvJellyOn" Content="Send playlists to Jellyfin"/>
        $(& $row 'Address' '<TextBox x:Name="SvJellyUrl" Height="32" ToolTip="Such as http://nas:8096"/>')
        $(& $row 'API key' '<PasswordBox x:Name="SvJellyKey" ToolTip="Jellyfin Dashboard, API Keys, +"/>')
        $(& $row 'User (optional)' '<TextBox x:Name="SvJellyUser" Height="32" ToolTip="Whose playlists they are. Left empty: the first administrator."/>')
        $(& $paths 'SvJellyPaths')
        <Button x:Name="SvJellyTest" Content="Test" HorizontalAlignment="Left" Margin="0,8,0,0"/>

        <TextBlock Text="Plex" Style="{StaticResource Head}"/>
        <CheckBox x:Name="SvPlexOn" Content="Send playlists to Plex (and Plexamp)"/>
        $(& $row 'Address' '<TextBox x:Name="SvPlexUrl" Height="32" ToolTip="Such as http://nas:32400"/>')
        $(& $row 'Token' '<PasswordBox x:Name="SvPlexToken" ToolTip="Your X-Plex-Token: in Plex Web, open a song, ... , Get Info, View XML; it is at the end of the address"/>')
        $(& $row 'Library (optional)' '<TextBox x:Name="SvPlexLibrary" Height="32" ToolTip="The music library to use. Left empty: every music library."/>')
        $(& $paths 'SvPlexPaths')
        <Button x:Name="SvPlexTest" Content="Test" HorizontalAlignment="Left" Margin="0,8,0,4"/>
      </StackPanel>
    </ScrollViewer>
  </DockPanel>
</Window>
"@.Replace('STYLES', $script:Styles)
    $w = New-XamlWindow $x $script:Window
    $w.Title = 'Music servers'
    $f = @{}
    foreach ($n in 'SvKinds', 'SvGonicOn', 'SvGonicFolder', 'SvGonicPick', 'SvGonicUser', 'SvGonicPaths', 'SvGonicTest', 'SvSubOn', 'SvSubFolder', 'SvSubPick', 'SvSubPaths', 'SvSubTest', 'SvJellyOn', 'SvJellyUrl', 'SvJellyKey', 'SvJellyUser', 'SvJellyPaths', 'SvJellyTest',
                   'SvPlexOn', 'SvPlexUrl', 'SvPlexToken', 'SvPlexLibrary', 'SvPlexPaths', 'SvPlexTest', 'SvSave', 'SvCancel') { $f[$n] = $w.FindName($n) }
    $s = $script:Settings
    $kinds = @([PmBuild]::SplitList([string]$s.ServerKinds))
    foreach ($c in $f.SvKinds.Children) { $c.IsChecked = ($kinds -contains [string]$c.Tag) }
    $f.SvGonicOn.IsChecked = [bool]$s.GonicOn; $f.SvGonicFolder.Text = $s.GonicFolder; $f.SvGonicUser.Text = $s.GonicUser
    $f.SvSubOn.IsChecked = [bool]$s.SubsonicOn; $f.SvSubFolder.Text = $s.SubsonicFolder
    $f.SvJellyOn.IsChecked = [bool]$s.JellyOn; $f.SvJellyUrl.Text = $s.JellyUrl; $f.SvJellyKey.Password = Unprotect-Secret $s.JellyKey; $f.SvJellyUser.Text = $s.JellyUser
    $f.SvPlexOn.IsChecked = [bool]$s.PlexOn; $f.SvPlexUrl.Text = $s.PlexUrl; $f.SvPlexToken.Password = Unprotect-Secret $s.PlexToken; $f.SvPlexLibrary.Text = $s.PlexLibrary
    # A new server starts with the music folders listed, ready for their server paths.
    $blank = (@($s.Folders | ForEach-Object { "$_ = " }) -join "`r`n")
    foreach ($k in 'Gonic', 'Subsonic', 'Jelly', 'Plex') { $v = [string]$s["$($k)Paths"]; $f["Sv$($k.Replace('Subsonic', 'Sub'))Paths"].Text = $(if ($v) { $v -replace "`r?`n", "`r`n" } else { $blank }) }

    $f.SvGonicPick.Add_Click({
        $d = New-Object HomeTools.FolderDialog
        $d.Description = "Gonic's playlists folder (GONIC_PLAYLISTS_PATH), as this PC sees it"
        if ($f.SvGonicFolder.Text -and (Test-Path -LiteralPath $f.SvGonicFolder.Text)) { $d.SelectedPath = $f.SvGonicFolder.Text }
        if ($d.ShowDialog() -eq 'OK') { $f.SvGonicFolder.Text = $d.SelectedPath }
    })
    $f.SvSubPick.Add_Click({
        $d = New-Object HomeTools.FolderDialog
        $d.Description = "Subsonic's playlists folder, as this PC sees it"
        if ($f.SvSubFolder.Text -and (Test-Path -LiteralPath $f.SvSubFolder.Text)) { $d.SelectedPath = $f.SvSubFolder.Text }
        if ($d.ShowDialog() -eq 'OK') { $f.SvSubFolder.Text = $d.SelectedPath }
    })
    $f.SvSubTest.Add_Click({
        $dir = $f.SvSubFolder.Text.Trim()
        $t = if (-not $dir) { 'Choose the playlists folder first.' } elseif (-not (Test-Path -LiteralPath $dir)) { "Can't reach $dir. Is the drive or NAS connected?" } else { "$dir is there." }
        $first = @($script:Songs | Select-Object -First 1)
        if ($first) { $sp = Convert-ServerPath $first[0].Path (Get-ServerMap $f.SvSubPaths.Text); $t += "`n`nA song such as`n$($first[0].Path)`nwill be listed as`n$(if ($sp) { $sp } else { '(not in any music folder above)' })`n`nThat must be where Subsonic finds it (in one of its music folders). Subsonic loads new and changed playlist files by itself, so they can take a while to show." }
        [void](Show-AppMessage $t -Title 'Subsonic' -Owner $w)
    })
    $f.SvGonicTest.Add_Click({
        $dir = $f.SvGonicFolder.Text.Trim()
        $t = if (-not $dir) { 'Choose the playlists folder first.' }
             elseif (-not (Test-Path -LiteralPath $dir)) { "Can't reach $dir. Is the drive or NAS connected?" }
             else {
                 $odd = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^\d+$' } | ForEach-Object Name)
                 "$dir is there." + $(if ($odd) { "`n`nGonic only shows playlists when every folder in it is a user number, and these aren't: $($odd -join ', '). Move them somewhere else." } else { '' })
             }
        $map = Get-ServerMap $f.SvGonicPaths.Text
        $first = @($script:Songs | Select-Object -First 1)
        if ($first) { $sp = Convert-ServerPath $first[0].Path $map; $t += "`n`nA song such as`n$($first[0].Path)`nwill be listed as`n$(if ($sp) { $sp } else { '(not in any music folder above)' })`n`nThat must be where Gonic finds it (under one of its GONIC_MUSIC_PATH folders)." }
        [void](Show-AppMessage $t -Title 'Gonic' -Owner $w)
    })
    $f.SvJellyTest.Add_Click({
        $w.Cursor = 'Wait'
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $c = Connect-Jellyfin $f.SvJellyUrl.Text.Trim() $f.SvJellyKey.Password.Trim() $f.SvJellyUser.Text.Trim()
            $t = "Connected. Playlists will belong to $($c.UserName). The server has $('{0:N0}' -f $c.Songs.Count) songs." + (Test-ServerMatch $c.Songs (Get-ServerMap $f.SvJellyPaths.Text))
        } catch { $t = "Couldn't connect: $($_.Exception.Message)" }
        $w.Cursor = $null
        [void](Show-AppMessage $t -Title 'Jellyfin' -Owner $w)
    })
    $f.SvPlexTest.Add_Click({
        $w.Cursor = 'Wait'
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $c = Connect-Plex $f.SvPlexUrl.Text.Trim() $f.SvPlexToken.Password.Trim() $f.SvPlexLibrary.Text.Trim()
            $t = "Connected. Music library: $($c.Libraries). It has $('{0:N0}' -f $c.Songs.Count) songs." + (Test-ServerMatch $c.Songs (Get-ServerMap $f.SvPlexPaths.Text))
        } catch { $t = "Couldn't connect: $($_.Exception.Message)" }
        $w.Cursor = $null
        [void](Show-AppMessage $t -Title 'Plex' -Owner $w)
    })
    $f.SvCancel.Add_Click({ $w.Close() })
    $f.SvSave.Add_Click({
        $clean = { param($t) (@(($t -split "`r?`n") | Where-Object { $_ -match '=\s*\S' }) -join "`n") }
        $s.ServerKinds = (@($f.SvKinds.Children | Where-Object { $_.IsChecked } | ForEach-Object { [string]$_.Tag }) -join ', ')
        $s.GonicOn = [bool]$f.SvGonicOn.IsChecked; $s.GonicFolder = $f.SvGonicFolder.Text.Trim(); $s.GonicUser = $(if ($f.SvGonicUser.Text.Trim() -match '^\d+$') { $f.SvGonicUser.Text.Trim() } else { '1' }); $s.GonicPaths = & $clean $f.SvGonicPaths.Text
        $s.SubsonicOn = [bool]$f.SvSubOn.IsChecked; $s.SubsonicFolder = $f.SvSubFolder.Text.Trim(); $s.SubsonicPaths = & $clean $f.SvSubPaths.Text
        $s.JellyOn = [bool]$f.SvJellyOn.IsChecked; $s.JellyUrl = $f.SvJellyUrl.Text.Trim(); $s.JellyKey = Protect-Secret $f.SvJellyKey.Password.Trim(); $s.JellyUser = $f.SvJellyUser.Text.Trim(); $s.JellyPaths = & $clean $f.SvJellyPaths.Text
        $s.PlexOn = [bool]$f.SvPlexOn.IsChecked; $s.PlexUrl = $f.SvPlexUrl.Text.Trim(); $s.PlexToken = Protect-Secret $f.SvPlexToken.Password.Trim(); $s.PlexLibrary = $f.SvPlexLibrary.Text.Trim(); $s.PlexPaths = & $clean $f.SvPlexPaths.Text
        $miss = @()
        if ($s.GonicOn -and -not ($s.GonicFolder -and $s.GonicPaths)) { $miss += 'Gonic needs its playlists folder and music folders' }
        if ($s.SubsonicOn -and -not ($s.SubsonicFolder -and $s.SubsonicPaths)) { $miss += 'Subsonic needs its playlists folder and music folders' }
        if ($s.JellyOn -and -not ($s.JellyUrl -and $s.JellyKey -and $s.JellyPaths)) { $miss += 'Jellyfin needs its address, API key and music folders' }
        if ($s.PlexOn -and -not ($s.PlexUrl -and $s.PlexToken -and $s.PlexPaths)) { $miss += 'Plex needs its address, token and music folders' }
        if ($miss) { [void](Show-AppMessage (($miss -join ".`n") + '.') -Title 'Music servers' -Owner $w); return }
        Save-AppSetting
        $script:UI.TxtServers.Text = Get-ServerSummary
        $w.Close()
        Set-Status "Music servers saved. $(Get-ServerSummary)$(if ($s.GonicOn -or $s.SubsonicOn -or $s.JellyOn -or $s.PlexOn) { ': press Save playlists to send them.' } else { '.' })"
    })
    [void]$w.ShowDialog()
}

# ---------------------------------------------------------------------------
#  Your own playlists: pick songs from your music, in your order
# ---------------------------------------------------------------------------
function Get-JsonList([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try {
        $j = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        return @($j | Where-Object { $_.Name })
    } catch { Write-AppLog "$(Split-Path -Leaf $Path) couldn't be read: $($_.Exception.Message)"; return @() }
}

function Save-JsonList([string]$Path, $Items) {
    try { ConvertTo-Json -InputObject @($Items) -Depth 4 | Set-Content -LiteralPath $Path -Encoding UTF8 }
    catch { Write-AppLog "$(Split-Path -Leaf $Path) couldn't be saved: $($_.Exception.Message)" }
}

function Show-PlaylistEditor {
    <# New playlist..., or (with -Name) changing one you made before. #>
    param([string]$Name)
    if ($null -eq $script:Songs) {
        [void](Show-AppMessage 'Press Read music first, so your songs are there to pick from.' -Title 'New playlist')
        return
    }
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1180" Height="740" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Page}" Foreground="{Ink}">
  <Window.Resources>
STYLES
    <DataTemplate x:Key="SongRow">
      <StackPanel>
        <TextBlock Text="{Binding Line}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
        <TextBlock Text="{Binding Info}" Foreground="{Soft}" FontSize="12" TextTrimming="CharacterEllipsis" Margin="0,1,0,0"/>
      </StackPanel>
    </DataTemplate>
  </Window.Resources>
  <DockPanel x:Name="EdRoot" Margin="18,16,18,14">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,14">
      <TextBlock Text="Playlist name" FontWeight="SemiBold" VerticalAlignment="Center" Margin="0,0,12,0"/>
      <TextBox x:Name="EdName" Height="34" Width="380" HorizontalAlignment="Left"/>
    </DockPanel>
    <DockPanel DockPanel.Dock="Bottom" Margin="0,14,0,0">
      <Button x:Name="EdDelete" DockPanel.Dock="Left" Content="Delete this playlist" Visibility="Collapsed"/>
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
        <Button x:Name="EdSave" Content="Save" Style="{StaticResource Accent}" MinWidth="90"/>
        <Button x:Name="EdCancel" Content="Cancel" MinWidth="90" Margin="0" IsCancel="True"/>
      </StackPanel>
      <TextBlock x:Name="EdNote" Foreground="{Soft}" VerticalAlignment="Center" Margin="4,0,12,0" TextWrapping="Wrap"/>
    </DockPanel>
    <Grid>
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <DockPanel>
        <TextBlock DockPanel.Dock="Top" Text="Your music" FontSize="16" FontWeight="SemiBold" Margin="2,0,0,8"/>
        <DockPanel DockPanel.Dock="Top">
          <Button x:Name="EdClearFind" DockPanel.Dock="Right" Content="Clear" Height="34" Margin="8,0,0,0" IsEnabled="False" ToolTip="Empty the search box"/>
          <Grid>
            <TextBox x:Name="EdFind" Height="34"/>
            <TextBlock x:Name="EdFindHint" Text="Search: artist, song, album, year or genre" Foreground="{Soft}" Margin="11,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>
        </DockPanel>
        <TextBlock x:Name="EdFound" DockPanel.Dock="Bottom" Foreground="{Soft}" Margin="2,8,0,0" TextWrapping="Wrap"/>
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="8" Padding="4" Margin="0,8,0,0">
          <ListBox x:Name="EdResults" SelectionMode="Extended" BorderThickness="0" Background="Transparent" ItemTemplate="{StaticResource SongRow}"
                   ScrollViewer.HorizontalScrollBarVisibility="Disabled" VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling"/>
        </Border>
      </DockPanel>
      <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="14,0">
        <Button x:Name="EdAdd" Content="Add  &#x2192;" Style="{StaticResource Accent}" Margin="0,0,0,8" ToolTip="Add the songs picked on the left (or double-click a song)"/>
        <Button x:Name="EdAddAll" Content="Add all shown" Margin="0,0,0,28"/>
        <Button x:Name="EdUp" Content="Move up" Margin="0,0,0,8"/>
        <Button x:Name="EdDown" Content="Move down" Margin="0,0,0,8"/>
        <Button x:Name="EdRemove" Content="Remove" Margin="0,0,0,8" ToolTip="Take the picked songs out (or press Delete)"/>
        <Button x:Name="EdClear" Content="Remove all" Margin="0"/>
      </StackPanel>
      <DockPanel Grid.Column="2">
        <TextBlock x:Name="EdCount" DockPanel.Dock="Top" FontSize="16" FontWeight="SemiBold" Margin="2,0,0,8"/>
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="8" Padding="4">
          <Grid>
            <TextBlock x:Name="EdEmpty" Text="Search on the left, then Add the songs you want." Foreground="{Soft}" TextWrapping="Wrap" TextAlignment="Center" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="30"/>
            <ListBox x:Name="EdList" SelectionMode="Extended" BorderThickness="0" Background="Transparent" ItemTemplate="{StaticResource SongRow}"
                     ScrollViewer.HorizontalScrollBarVisibility="Disabled" VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling"/>
          </Grid>
        </Border>
      </DockPanel>
    </Grid>
  </DockPanel>
</Window>
'@.Replace('STYLES', $script:Styles)
    $w = New-XamlWindow $x $script:Window
    if ($script:Zoom -gt 1.01) {
        $w.FindName('EdRoot').LayoutTransform = New-Object Windows.Media.ScaleTransform $script:Zoom, $script:Zoom
        $w.Width *= $script:Zoom; $w.Height *= $script:Zoom
    }
    $ed = @{}
    foreach ($n in 'EdName', 'EdDelete', 'EdSave', 'EdCancel', 'EdNote', 'EdFind', 'EdFindHint', 'EdClearFind', 'EdFound', 'EdResults', 'EdAdd', 'EdAddAll',
                   'EdUp', 'EdDown', 'EdRemove', 'EdClear', 'EdCount', 'EdEmpty', 'EdList') { $ed[$n] = $w.FindName($n) }
    $chosen = New-Object 'System.Collections.ObjectModel.ObservableCollection[PmSong]'
    $have = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $ed.EdList.ItemsSource = $chosen
    $old = $null
    if ($Name) {
        $old = @($script:Mine | Where-Object { $_.Name -eq $Name })[0]
        $byPath = [PmBuild]::PathIndex($script:Songs)
        $gone = 0
        foreach ($pth in @($old.Paths)) { $song = $null; if ($byPath.TryGetValue([string]$pth, [ref]$song)) { $chosen.Add($song); [void]$have.Add($song.Path) } else { $gone++ } }
        $ed.EdName.Text = $Name
        $ed.EdDelete.Visibility = 'Visible'
        $w.Title = "Change playlist: $Name"
        if ($gone) { $ed.EdNote.Text = "$gone of its songs aren't in your music folders any more, so they're left out." }
    } else { $w.Title = 'New playlist' }

    $showCount = {
        $secs = 0; foreach ($c in $chosen) { $secs += $c.Seconds }
        $ed.EdCount.Text = "In the playlist: $('{0:N0}' -f $chosen.Count) song$(if ($chosen.Count -ne 1) { 's' })  ·  $([PmText]::Long($secs))"
        $ed.EdEmpty.Visibility = if ($chosen.Count) { 'Collapsed' } else { 'Visible' }
    }
    $search = {
        $found = [PmBuild]::Find($script:Songs, $ed.EdFind.Text, 2000)
        $ed.EdResults.ItemsSource = $found
        $n = [PmBuild]::LastFound
        $ed.EdFound.Text = if ($n -gt $found.Count) { "$('{0:N0}' -f $n) songs match; the first $('{0:N0}' -f $found.Count) are shown. Type more to narrow it down." }
                           else { "$('{0:N0}' -f $n) song$(if ($n -ne 1) { 's' }) shown. Ctrl or Shift + click picks several." }
    }
    $add = {
        param($Songs)
        $added = 0
        foreach ($sg in @($Songs)) { if ($sg -and $have.Add($sg.Path)) { $chosen.Add($sg); $added++ } }
        & $showCount
        if ($added) { $ed.EdList.ScrollIntoView($chosen[$chosen.Count - 1]) }
    }
    $addPicked = {
        # in the order they are listed, not the order they were clicked
        $picked = @($ed.EdResults.SelectedItems)
        $list = $ed.EdResults.ItemsSource
        & $add (@($picked | Sort-Object { $list.IndexOf($_) }))
    }
    $remove = {
        foreach ($sg in @($ed.EdList.SelectedItems)) { [void]$chosen.Remove($sg); [void]$have.Remove($sg.Path) }
        & $showCount
    }
    $move = {
        param([int]$By)
        $i = $ed.EdList.SelectedIndex
        if ($i -lt 0 -or $ed.EdList.SelectedItems.Count -ne 1) { return }
        $j = $i + $By
        if ($j -lt 0 -or $j -ge $chosen.Count) { return }
        $chosen.Move($i, $j); $ed.EdList.SelectedIndex = $j; $ed.EdList.ScrollIntoView($chosen[$j])
    }

    $typing = New-Object Windows.Threading.DispatcherTimer
    $typing.Interval = [TimeSpan]::FromMilliseconds(250)
    $typing.Add_Tick({ $typing.Stop(); & $search })
    $ed.EdFind.Add_TextChanged({
        $ed.EdFindHint.Visibility = if ($ed.EdFind.Text) { 'Collapsed' } else { 'Visible' }
        $ed.EdClearFind.IsEnabled = [bool]$ed.EdFind.Text
        $typing.Stop(); $typing.Start()
    })
    # Esc is left alone here: it closes this window (Cancel).
    $ed.EdClearFind.Add_Click({ $ed.EdFind.Clear(); [void]$ed.EdFind.Focus() })
    $ed.EdAdd.Add_Click({ & $addPicked })
    $ed.EdAddAll.Add_Click({ & $add $ed.EdResults.ItemsSource })
    $ed.EdResults.Add_MouseDoubleClick({ if ($ed.EdResults.SelectedItem) { & $add $ed.EdResults.SelectedItem } })
    $ed.EdResults.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { & $addPicked; $e.Handled = $true } })
    $ed.EdRemove.Add_Click({ & $remove })
    $ed.EdList.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Delete') { & $remove; $e.Handled = $true } })
    $ed.EdClear.Add_Click({ $chosen.Clear(); $have.Clear(); & $showCount })
    $ed.EdUp.Add_Click({ & $move -1 })
    $ed.EdDown.Add_Click({ & $move 1 })
    $ed.EdCancel.Add_Click({ $w.Close() })
    $ed.EdSave.Add_Click({
        $nm = ($ed.EdName.Text -replace '[\\/:*?"<>|]', '').Trim().TrimEnd('.')
        if (-not $nm) { [void](Show-AppMessage 'Give the playlist a name first.' -Owner $w); $ed.EdName.Focus(); return }
        if (-not $chosen.Count) { [void](Show-AppMessage 'Add at least one song first.' -Owner $w); return }
        $clash = @($script:Mine | Where-Object { $_.Name -eq $nm -and $_.Name -ne $Name })
        if ($clash.Count -and -not (Show-AppMessage "You already have a playlist called ""$nm"". Replace it with this one?" -YesText 'Replace' -NoText 'Go back' -Owner $w)) { return }
        $script:Mine = @($script:Mine | Where-Object { $_.Name -ne $nm -and $_.Name -ne $Name }) +
                       [pscustomobject]@{ Name = $nm; Paths = @($chosen | ForEach-Object { $_.Path }) }
        Save-JsonList $script:MinePath $script:Mine
        $w.Close()
        Update-Plan
        $script:UI.PillMine.IsChecked = $true
        Set-Status "Saved your playlist ""$nm"" ($($chosen.Count) songs). Press Save playlists to write it out with the others."
    })
    $ed.EdDelete.Add_Click({
        if (-not (Show-AppMessage "Delete your playlist ""$Name""? The next Save playlists sends its file to the Recycle Bin." -YesText 'Delete' -NoText 'Keep it' -Owner $w)) { return }
        $script:Mine = @($script:Mine | Where-Object { $_.Name -ne $Name })
        Save-JsonList $script:MinePath $script:Mine
        $w.Close()
        Update-Plan
        Set-Status "Deleted your playlist ""$Name"". Save playlists to tidy away its file."
    })
    $w.Add_ContentRendered({ & $search; & $showCount; if ($Name) { $ed.EdFind.Focus() } else { $ed.EdName.Focus() } })
    $w.Add_Closed({ $typing.Stop() })
    [void]$w.ShowDialog()
}

# ---------------------------------------------------------------------------
#  Importing playlists
# ---------------------------------------------------------------------------
function Get-Imports {
    <# The imported playlists: name, where it came from, the songs it matched and what wasn't found. #>
    if (-not (Test-Path -LiteralPath $script:ImportsPath)) { return @() }
    try {
        $j = Get-Content -LiteralPath $script:ImportsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        return @($j | Where-Object { $_.Name })     # piping the variable lists each playlist (5.1 hands an array over whole)
    }
    catch { Write-AppLog "imports.json couldn't be read: $($_.Exception.Message)"; return @() }
}

function Save-Imports {
    try { ConvertTo-Json -InputObject @($script:Imports) -Depth 4 | Set-Content -LiteralPath $script:ImportsPath -Encoding UTF8 }
    catch { Write-AppLog "imports.json couldn't be saved: $($_.Exception.Message)" }
}

function Remove-Import {
    <# Takes an imported playlist off the list. Its file on disk is kept: it is no longer counted as
       made here, so later saves neither change it nor send it to the Recycle Bin. True if removed. #>
    param($List, [Windows.Window]$Owner = $script:Window)
    if (-not $List -or $List.Kind -ne 'Imported') { return $false }
    $name = [string]$List.Name
    $file = [string]$List.File
    $there = $file -and (Test-Path -LiteralPath $file)
    $text = "Take ""$name"" off Playlist Maker's list?"
    $text += if ($there) { "`n`nIts playlist file stays where it is:`n$file`n`nPlaylist Maker won't change it or send it to the Recycle Bin." }
             else { "`n`nNo file is deleted." }
    $text += ' The playlist you imported it from is not touched.'
    if (-not (Show-AppMessage $text -Title 'Remove from list' -YesText 'Remove from list' -NoText 'Cancel' -Owner $Owner)) { return $false }
    $script:Imports = @($script:Imports | Where-Object { $_.Name -ne $name })
    Save-Imports
    # No longer "made here": the next save leaves the file alone.
    $made = Get-NameSet $script:MadePath
    if ($file -and $made.Remove($file)) { Save-NameSet $script:MadePath $made }
    Update-Plan
    Set-Status $(if ($there) { "Removed ""$name"" from the list. Its playlist file was kept." } else { "Removed ""$name"" from the list." }) 'Good'
    Write-AppLog "Removed import $name (file kept: $file)"
    return $true
}

function Import-Playlists {
    param([string[]]$Files)      # given: import these without asking (otherwise the Open box asks)
    if ($null -eq $script:Songs) {
        [void](Show-AppMessage 'Press Read music first, so the songs in the playlists can be found in your music folders.' -Title 'Import playlists')
        return
    }
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Import playlists'
    $dlg.Filter = 'Playlists (*.m3u, *.m3u8, *.pls, *.wpl, *.zpl, *.xspf)|*.m3u;*.m3u8;*.pls;*.wpl;*.zpl;*.xspf|All files (*.*)|*.*'
    $dlg.Multiselect = $true
    if (-not $Files) {
        if (-not $dlg.ShowDialog($script:Window)) { return }
        $Files = $dlg.FileNames
    }
    $done = @(); $failed = @(); $lost = New-Object 'System.Collections.Generic.List[string]'
    $found = 0; $total = 0
    foreach ($f in $Files) {
        try {
            $entries = [PmImport]::Parse($f)
            $miss = New-Object 'System.Collections.Generic.List[string]'
            $songs = [PmImport]::Match($entries, $script:Songs, $miss)
            $name = [IO.Path]::GetFileNameWithoutExtension($f)
            $script:Imports = @($script:Imports | Where-Object { $_.Name -ne $name }) + [pscustomobject]@{
                Name = $name; From = $f; Paths = @($songs | ForEach-Object { $_.Path }); NotFound = @($miss) }
            $found += $songs.Count; $total += $entries.Count
            foreach ($m in $miss) { $lost.Add("$($name):  $m") }
            $done += $name
            Write-AppLog "Imported $f : $($songs.Count) of $($entries.Count) found"
        } catch { $failed += [IO.Path]::GetFileName($f); Write-AppLog "Couldn't import $($f): $($_.Exception.Message)" }
    }
    Save-Imports
    Update-Plan
    if ($done.Count) { $script:UI.PillImported.IsChecked = $true }
    $msg = "Imported $($done.Count) playlist$(if ($done.Count -ne 1) { 's' }): $('{0:N0}' -f $found) of $('{0:N0}' -f $total) songs found in your music."
    if ($failed.Count) { $msg += " Couldn't read $($failed -join ', ')." }
    if ($lost.Count) {
        $list = ($lost | Select-Object -First 20) -join "`n"
        $more = if ($lost.Count -gt 20) { "`n... and $($lost.Count - 20) more" } else { '' }
        [void](Show-AppMessage "$msg`n`nThese weren't found, so they're left out:`n`n$list$more" -Title 'Import playlists')
    }
    Set-Status ($msg + ' Press Save playlists to save them.') $(if ($failed.Count -or $lost.Count) { 'Warn' } else { 'Soft' })
}

# ---------------------------------------------------------------------------
#  Start
# ---------------------------------------------------------------------------
try {
    $window = New-XamlWindow $mainXaml
    $script:Window = $window
    $window.Title = "$script:AppName v$script:AppVersion"
    # A roomy window: most of the screen, never smaller than 1230 x 780 (when the screen has room).
    $area = [Windows.SystemParameters]::WorkArea
    $window.Width  = [Math]::Min($area.Width, [Math]::Max(1230, $area.Width * 0.88))
    $window.Height = [Math]::Min($area.Height, [Math]::Max(780, $area.Height * 0.88))
    # On a big screen everything is drawn larger too (text, buttons, lists), not just the window.
    $zoom = [Math]::Max(1.0, [Math]::Min(1.3, $area.Width / 1900.0))
    if ($zoom -gt 1.01) { $window.FindName('Root').LayoutTransform = New-Object Windows.Media.ScaleTransform $zoom, $zoom }
    $script:Zoom = $zoom
    $icon = Get-AssetImage 'Playlist-Maker.ico'
    if ($icon) { $window.Icon = $icon }
    $ui = @{}
    foreach ($n in 'BtnOpen', 'BtnLook', 'BtnHelp', 'BtnAbout', 'TxtStatus', 'Progress', 'TxtNoFolders', 'LstFolders', 'BtnAdd', 'BtnRemove', 'TxtSearchHint',
                   'ChkDecades', 'ChkGenres', 'ChkArtists', 'ChkMixes', 'ChkGroups', 'ChkShuffles', 'TxtShuffles', 'TxtSkip', 'BtnGroups', 'TxtMin', 'CmbOrder', 'CmbArtist', 'CmbPaths', 'CmbType', 'CmbSave',
                   'PanelSub', 'TxtSub', 'PanelOne', 'TxtOne', 'BtnOne', 'BtnRead', 'BtnSave', 'TxtSummary', 'TxtSearch', 'BtnClearSearch',
                   'PillAll', 'PillDecade', 'PillGenre', 'PillArtist', 'PillMix', 'PillGroup', 'PillShuffle', 'PillImported', 'PillMine', 'TxtEmpty', 'LstPlans', 'BtnImport', 'BtnNew', 'BtnForget', 'BtnServers', 'TxtServers') { $ui[$n] = $window.FindName($n) }
    $script:UI = $ui

    $script:Imports = @(Get-Imports)
    $script:Mine = @(Get-JsonList $script:MinePath)
    Show-Folders
    Show-Options
    Show-Plan

    $setLook = { $ui.BtnLook.Content = switch ($script:Settings.Look) { 'Dark' { 'Look: Dark' } 'System' { 'Look: Auto' } default { 'Look: Light' } } }
    & $setLook
    $ui.BtnLook.ToolTip = 'Light, dark, or the same as Windows. Used the next time the app starts.'
    $ui.BtnLook.Add_Click({
        $script:Settings.Look = switch ($script:Settings.Look) { 'Light' { 'Dark' } 'Dark' { 'System' } default { 'Light' } }
        Save-AppSetting; & $setLook
        Set-Status 'Look saved. It is used the next time the app starts.'
    })
    $ui.BtnHelp.Add_Click({ Show-Help })
    $window.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'F1') { $e.Handled = $true; Show-Help } })
    $ui.BtnAbout.Add_Click({ Show-About -Owner $window })
    $ui.BtnOpen.Add_Click({ Invoke-Safely { $f = Get-PlaylistFolder; if ($f) { Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$f`"" } } })

    $ui.BtnAdd.Add_Click({ Invoke-Safely { Add-MusicFolder } })
    $ui.BtnRemove.Add_Click({ Invoke-Safely { Remove-MusicFolder } })
    $ui.LstFolders.Add_SelectionChanged({ $ui.BtnRemove.IsEnabled = [bool]$ui.LstFolders.SelectedItem })

    foreach ($c in 'ChkDecades', 'ChkGenres', 'ChkArtists', 'ChkMixes', 'ChkGroups', 'ChkShuffles') {
        $ui[$c].Add_Checked({ Invoke-Safely { Read-Options } }); $ui[$c].Add_Unchecked({ Invoke-Safely { Read-Options } })
    }
    foreach ($c in 'CmbOrder', 'CmbArtist', 'CmbPaths', 'CmbType', 'CmbSave') { $ui[$c].Add_SelectionChanged({ Invoke-Safely { Read-Options } }) }
    # Typed boxes: worked out once typing pauses, not on every key.
    $typing = New-Object Windows.Threading.DispatcherTimer
    $typing.Interval = [TimeSpan]::FromMilliseconds(500)
    $typing.Add_Tick({ $typing.Stop(); Invoke-Safely { Read-Options } })
    $ui.TxtMin.Add_TextChanged({ $typing.Stop(); $typing.Start() })
    $ui.TxtShuffles.Add_TextChanged({ $typing.Stop(); $typing.Start() })
    $ui.TxtSkip.Add_TextChanged({ $typing.Stop(); $typing.Start() })
    $ui.BtnGroups.Add_Click({ Invoke-Safely { Show-GroupEditor } })
    $ui.TxtSub.Add_TextChanged({ $typing.Stop(); $typing.Start() })
    $ui.TxtMin.Add_PreviewTextInput({ param($s, $e) if ($e.Text -notmatch '^\d+$') { $e.Handled = $true } })
    $ui.BtnOne.Add_Click({ Invoke-Safely { [void](Select-PlaylistFolder) } })
    $ui.TxtServers.Text = Get-ServerSummary
    $ui.BtnServers.Add_Click({ Invoke-Safely { Show-ServerSetup } })

    $searching = New-Object Windows.Threading.DispatcherTimer
    $searching.Interval = [TimeSpan]::FromMilliseconds(220)
    $searching.Add_Tick({ $searching.Stop(); Show-Plan })
    $ui.TxtSearch.Add_TextChanged({
        $ui.TxtSearchHint.Visibility = if ($ui.TxtSearch.Text) { 'Collapsed' } else { 'Visible' }
        $ui.BtnClearSearch.IsEnabled = [bool]$ui.TxtSearch.Text
        $searching.Stop(); $searching.Start()
    })
    $ui.BtnClearSearch.Add_Click({ $ui.TxtSearch.Clear(); [void]$ui.TxtSearch.Focus() })
    $ui.TxtSearch.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $ui.TxtSearch.Text) { $e.Handled = $true; $ui.TxtSearch.Clear() } })
    foreach ($p in 'PillAll', 'PillDecade', 'PillGenre', 'PillArtist', 'PillMix', 'PillGroup', 'PillShuffle', 'PillImported', 'PillMine') { $ui[$p].Add_Checked({ if ($script:UI) { Show-Plan } }) }
    $ui.LstPlans.Add_MouseDoubleClick({
        $l = $ui.LstPlans.SelectedItem
        if ($l -and $l.Kind -eq 'Mine') { Invoke-Safely { Show-PlaylistEditor -Name $l.Name } }
        elseif ($l) { Show-SongList "$($l.Kind): $($l.Name)" "$($l.Name)  ·  $($l.Info)" $l.Songs $(if ($l.Kind -eq 'Imported') { $l }) }
    })
    $ui.LstPlans.Add_SelectionChanged({
        $ui.BtnOpen.IsEnabled = [bool](Get-PlaylistFolder)
        $sel = $ui.LstPlans.SelectedItem
        $ui.BtnForget.Visibility = if ($sel -and $sel.Kind -eq 'Imported') { 'Visible' } else { 'Collapsed' }
    })
    $ui.BtnForget.Add_Click({ Invoke-Safely { [void](Remove-Import $ui.LstPlans.SelectedItem) } })
    $ui.LstPlans.Add_KeyDown({
        param($s, $e)
        if ($e.Key -eq 'Delete' -and $ui.LstPlans.SelectedItem -and $ui.LstPlans.SelectedItem.Kind -eq 'Imported') {
            $e.Handled = $true
            Invoke-Safely { [void](Remove-Import $ui.LstPlans.SelectedItem) }
        }
    })

    $ui.BtnRead.Add_Click({ Invoke-Safely { Start-Read } })
    $ui.BtnImport.Add_Click({ Invoke-Safely { Import-Playlists } })
    $ui.BtnNew.Add_Click({ Invoke-Safely { Show-PlaylistEditor } })
    $ui.BtnSave.Add_Click({ Invoke-Safely { Save-Playlists } })
    $ui.TxtStatus.Add_MouseLeftButtonUp({ if ($script:StatusClick) { Invoke-Safely $script:StatusClick } })

    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(250)
    $timer.Add_Tick({ try { Update-Read } catch { Write-AppLog "Update: $($_.Exception.Message)" } })
    $window.Add_ContentRendered({
        $timer.Start()
        if ($script:Settings.Folders.Count) { Set-Status 'Press Read music to read your music folders.' }
        else { Set-Status 'Start by adding your music folders (Add folder... on the left).' }
    })
    $window.Add_Closing({ [PmScan]::Cancel = $true })
    $window.Add_Closed({ $timer.Stop() })
    Write-AppLog "Started v$script:AppVersion from $script:ProgramDir"
    [void]$window.ShowDialog()
} catch {
    Write-AppLog "Error: $($_.Exception.Message)"
    [void][Windows.MessageBox]::Show("$script:AppName couldn't start:`n`n$($_.Exception.Message)`n`nDetails are in $script:LogPath", $script:AppName, 'OK', 'Error')
    exit 1
}
