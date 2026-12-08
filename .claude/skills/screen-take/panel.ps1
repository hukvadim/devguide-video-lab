# Control panel (WPF) on the side monitor: scene, devices, teleprompter, scenario beats, record / pause / stop.
# Everything goes through rec.ps1 / do.ps1 and the flag files, so Claude and the panel share one state.
# Start without any console window: conhost.exe --headless powershell -STA -File panel.ps1 (desktop shortcut: install-shortcut.ps1).
#   panel.ps1 -check phone|mic   background device checks the panel runs itself (no window)
param([string]$check)
$root = $PSScriptRoot
$cfg = Get-Content "$root\config.json" -Raw | ConvertFrom-Json

if ($check -eq 'phone') {   # also used by rec.ps1 and pair-qr.ps1: prints "ok <serial>" or "no"
  function Dev { adb devices | Select-String '^(\S+)\s+device$' | ForEach-Object { $_.Matches[0].Groups[1].Value } | Select-Object -First 1 }
  # 1) saved address; 2) the port announced over mDNS; 3) mDNS finds nothing on this network, and the wireless-debugging
  # port changes on every toggle/reboot, so scan the phone's IP (30000-49999, ~7 s) for the open port. The found one is saved.
  if (-not (Dev)) { adb connect $cfg.phone 2>&1 | Out-Null }
  if (-not (Dev)) { adb mdns services 2>&1 | Select-String '_adb-tls-connect' | ForEach-Object { if ("$_" -match '(\d+\.\d+\.\d+\.\d+:\d+)') { adb connect $Matches[1] 2>&1 | Out-Null } } }
  $ip = ($cfg.phone -split ':')[0]
  if (-not (Dev) -and (Test-Connection $ip -Count 1 -Quiet)) {
    for ($b = 30000; $b -lt 50000 -and -not (Dev); $b += 2000) {
      $socks = for ($p = $b; $p -lt $b + 2000; $p++) { $c = New-Object Net.Sockets.TcpClient; [pscustomobject]@{ p = $p; c = $c; t = $c.ConnectAsync($ip, $p) } }
      Start-Sleep -Milliseconds 700
      $open = @($socks | Where-Object { $_.t.Status -eq 'RanToCompletion' } | ForEach-Object p); $socks | ForEach-Object { $_.c.Dispose() }
      foreach ($p in $open) { if ((adb connect "${ip}:$p" 2>&1 | Out-String) -match 'connected to') { break } }
    }
  }
  $s = Dev
  if ($s -match '^\d+\.\d+\.\d+\.\d+:\d+$' -and $s -ne $cfg.phone) { $cfg.phone = $s; $cfg | ConvertTo-Json | Set-Content "$root\config.json" -Encoding UTF8 }
  if ($s) { "ok $s" } else { 'no' }; exit
}
if ($check -eq 'mic') {   # 3 s of the configured mic into a temp wav; the panel reads its tail live for the meter
  $wav = "$env:TEMP\screen-take\mictest.wav"; New-Item -ItemType Directory -Force (Split-Path $wav) | Out-Null; Remove-Item $wav -ErrorAction SilentlyContinue
  cmd /c "ffmpeg -hide_banner -loglevel error -y -f dshow -audio_buffer_size 50 -i audio=`"$($cfg.mic)`" -t 3 -ar 48000 -ac 1 -c:a pcm_s16le `"$wav`" 2>&1" | Out-Null
  if ((Test-Path $wav) -and (Get-Item $wav).Length -gt 30000) { 'ok' } else { 'fail' }; exit
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, Microsoft.VisualBasic
Add-Type @'
using System; using System.Runtime.InteropServices;
public class SW {
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
}
'@
# one panel: a second launch raises the open one (a killed panel leaves an abandoned mutex, which is ours to take)
$mtx = New-Object Threading.Mutex($false, 'devguide-screen-take-panel')
try { $own = $mtx.WaitOne(0) } catch [Threading.AbandonedMutexException] { $own = $true }
if (-not $own) {
  Get-Process powershell -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID -and $_.MainWindowTitle -eq 'Запис' } | ForEach-Object { [SW]::ShowWindow($_.MainWindowHandle, 9) | Out-Null; [SW]::SetForegroundWindow($_.MainWindowHandle) | Out-Null }
  exit
}
$logFile = "$env:TEMP\screen-take\panel.log"; New-Item -ItemType Directory -Force (Split-Path $logFile) | Out-Null
function LogErr($e) { Add-Content $logFile "$(Get-Date -Format s) $e" -Encoding UTF8 -ErrorAction SilentlyContinue }

# global hotkeys (work while another window has focus): F7 record/stop, F8 pause/resume, F9 hold the scenario,
# F10 next beat, F11 reread the section, Alt+0..9 jump to section N
Add-Type -ReferencedAssemblies System.Windows.Forms @'
using System; using System.Windows.Forms; using System.Runtime.InteropServices;
public class HK : NativeWindow {
  [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr h, int id, uint mod, uint vk);
  public static int Last;
  public HK() { CreateHandle(new CreateParams()); RegisterHotKey(Handle, 1, 0, 0x78); RegisterHotKey(Handle, 2, 0, 0x79); RegisterHotKey(Handle, 3, 0, 0x7A); RegisterHotKey(Handle, 4, 0, 0x76); RegisterHotKey(Handle, 5, 0, 0x77); for (int n = 0; n < 10; n++) RegisterHotKey(Handle, 10 + n, 1, (uint)(0x30 + n)); }
  protected override void WndProc(ref Message m) { if (m.Msg == 0x312) Last = (int)m.WParam; base.WndProc(ref m); }
}
'@
$hk = New-Object HK

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Запис" Width="600" Height="960" MinWidth="460" MinHeight="640" WindowStyle="None" ResizeMode="CanResize"
        Background="#18181B" Foreground="White" FontFamily="Segoe UI" Topmost="True" WindowStartupLocation="Manual">
  <WindowChrome.WindowChrome><WindowChrome CaptionHeight="0" ResizeBorderThickness="6" GlassFrameThickness="0" CornerRadius="0"/></WindowChrome.WindowChrome>
  <Window.Resources>
    <Style x:Key="B" TargetType="Button">
      <Setter Property="Background" Value="#27272A"/><Setter Property="Foreground" Value="White"/>
      <Setter Property="FontSize" Value="14"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/><Setter Property="Padding" Value="10,6"/><Setter Property="Margin" Value="3"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="Button">
          <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="10" Padding="{TemplateBinding Padding}">
            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center">
              <ContentPresenter.Resources><Style TargetType="TextBlock"><Setter Property="TextAlignment" Value="Center"/><Setter Property="TextWrapping" Value="Wrap"/></Style></ContentPresenter.Resources>
            </ContentPresenter>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.85"/></Trigger>
            <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.7"/></Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="bd" Property="Opacity" Value="0.35"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <Style TargetType="Button" BasedOn="{StaticResource B}"/>
    <Style x:Key="Ghost" TargetType="Button" BasedOn="{StaticResource B}">
      <Setter Property="Background" Value="Transparent"/><Setter Property="Foreground" Value="#A1A1AA"/><Setter Property="FontSize" Value="13"/><Setter Property="Padding" Value="8,4"/>
    </Style>
    <Style x:Key="Chip" TargetType="Border">
      <Setter Property="Background" Value="#27272A"/><Setter Property="CornerRadius" Value="10"/><Setter Property="Padding" Value="8,7"/><Setter Property="Margin" Value="3"/><Setter Property="Cursor" Value="Hand"/>
    </Style>
  </Window.Resources>
  <Border BorderBrush="#3F3F46" BorderThickness="1">
  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- header: status pill + window buttons; drag anywhere here -->
    <Grid x:Name="hdr" Grid.Row="0" Background="Transparent" Margin="14,10,8,2">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <Border x:Name="pill" CornerRadius="15" Padding="14,5" Background="#27272A">
          <TextBlock x:Name="state" Text="Готово до запису" FontSize="17" FontWeight="Bold" Foreground="#A1A1AA"/>
        </Border>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal">
        <Button x:Name="help" Style="{StaticResource Ghost}" Content="?" FontSize="16" ToolTip="Гарячі клавіші й підказки"/>
        <Button x:Name="pin" Style="{StaticResource Ghost}" Content="📌" ToolTip="Поверх усіх вікон: так"/>
        <Button x:Name="minb" Style="{StaticResource Ghost}" Content="—" ToolTip="Згорнути"/>
        <Button x:Name="closeb" Style="{StaticResource Ghost}" Content="✕" ToolTip="Закрити пульт"/>
      </StackPanel>
    </Grid>

    <!-- scene -->
    <Grid Grid.Row="1" Margin="11,4,11,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <Button x:Name="scene" Content="сцена ▾" FontSize="15" Padding="12,8" ToolTip="Вибрати сцену (папка public/ideas)"/>
      <Button x:Name="newScene" Grid.Column="1" Content="+  Нова" Padding="14,8" ToolTip="Нова сцена: папка й prompter.txt у Блокноті"/>
      <Button x:Name="dir" Grid.Column="2" Content="📁" Padding="14,8" ToolTip="Відкрити папку сцени"/>
    </Grid>

    <!-- devices: colour = state, click = check -->
    <UniformGrid Grid.Row="2" Columns="4" Margin="11,4,11,0">
      <Border x:Name="chScreen" Style="{StaticResource Chip}" ToolTip="Основний екран 1920×1080 (пишеться під час запису)">
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Center"><Ellipse x:Name="dScreen" Width="10" Height="10" Fill="#52525B" Margin="0,0,7,0"/><TextBlock x:Name="tScreen" Text="Екран" FontSize="13" FontWeight="SemiBold"/></StackPanel>
      </Border>
      <Border x:Name="chCam" Style="{StaticResource Chip}" ToolTip="Клік: показати кадр камери (ще раз = закрити)">
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Center"><Ellipse x:Name="dCam" Width="10" Height="10" Fill="#52525B" Margin="0,0,7,0"/><TextBlock x:Name="tCam" Text="Камера" FontSize="13" FontWeight="SemiBold"/></StackPanel>
      </Border>
      <Border x:Name="chMic" Style="{StaticResource Chip}" ToolTip="Клік: тест мікрофона 3 с, скажи щось">
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Center"><Ellipse x:Name="dMic" Width="10" Height="10" Fill="#52525B" Margin="0,0,7,0"/><TextBlock x:Name="tMic" Text="Мікрофон" FontSize="13" FontWeight="SemiBold"/></StackPanel>
      </Border>
      <Border x:Name="chPhone" Style="{StaticResource Chip}" ToolTip="Телефон-камера по Wi-Fi. Клік: перепідключити; якщо не вийде, QR">
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Center"><Ellipse x:Name="dPhone" Width="10" Height="10" Fill="#52525B" Margin="0,0,7,0"/><TextBlock x:Name="tPhone" Text="Телефон" FontSize="13" FontWeight="SemiBold"/></StackPanel>
      </Border>
    </UniformGrid>

    <!-- info line + mic meter -->
    <Grid Grid.Row="3" Margin="16,4,16,2">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <TextBlock x:Name="info" Text="" FontSize="12.5" Foreground="#A1A1AA" TextWrapping="Wrap"/>
      <Border x:Name="meter" Grid.Row="1" Height="6" CornerRadius="3" Background="#27272A" Margin="0,5,0,0" Visibility="Collapsed">
        <Border x:Name="meterFill" HorizontalAlignment="Left" Width="0" CornerRadius="3" Background="#6EDC8C"/>
      </Border>
    </Grid>

    <!-- teleprompter -->
    <Border Grid.Row="4" Background="Black" CornerRadius="14" Margin="14,6,14,4" ClipToBounds="True">
      <Grid>
        <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
        <ScrollViewer x:Name="sv" VerticalScrollBarVisibility="Hidden" Padding="20,6,20,0" Focusable="False">
          <StackPanel x:Name="doc"/>
        </ScrollViewer>
        <Border x:Name="cd" Background="Black" Visibility="Collapsed" CornerRadius="14">
          <TextBlock x:Name="cdText" Text="3" FontSize="130" FontWeight="Bold" Foreground="#D6FF3D" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <Border Grid.Row="1" Background="#111113" Padding="6,3">
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Button x:Name="play" Style="{StaticResource Ghost}" Content="▶  Суфлер" Foreground="White" FontSize="14" ToolTip="Прокрутка суфлера: старт / пауза"/>
            <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Center">
              <Button x:Name="slow" Style="{StaticResource Ghost}" Content="−" FontSize="18" ToolTip="Повільніше"/>
              <TextBlock x:Name="speedT" Text="швидкість 0,8" Foreground="#A1A1AA" FontSize="12.5" VerticalAlignment="Center" MinWidth="92" TextAlignment="Center"/>
              <Button x:Name="fast" Style="{StaticResource Ghost}" Content="+" FontSize="18" ToolTip="Швидше"/>
            </StackPanel>
            <StackPanel Grid.Column="2" Orientation="Horizontal">
              <Button x:Name="fm" Style="{StaticResource Ghost}" Content="A−" ToolTip="Менший шрифт"/>
              <TextBlock x:Name="fontT" Text="22" Foreground="#A1A1AA" FontSize="12.5" VerticalAlignment="Center" MinWidth="24" TextAlignment="Center"/>
              <Button x:Name="fp" Style="{StaticResource Ghost}" Content="A+" ToolTip="Більший шрифт"/>
            </StackPanel>
          </Grid>
        </Border>
      </Grid>
    </Border>

    <!-- scenario -->
    <Grid Grid.Row="5" Margin="11,2,11,0">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <Grid.ColumnDefinitions><ColumnDefinition Width="96"/><ColumnDefinition Width="96"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <Button x:Name="back" Content="◀ Назад" Height="62" FontSize="13" ToolTip="Крок назад: лише вказівник і суфлер"/>
      <Button x:Name="retake" Grid.Column="1" Content="↻ Дубль" Height="62" FontSize="13" ToolTip="Ще раз цей крок; запис триває, мітка для монтажу"/>
      <Button x:Name="next" Grid.Column="2" Content="Далі ▶" Height="62" FontSize="15" Background="#2D64DC" ToolTip="Наступний крок сценарію (F10)"/>
      <Grid Grid.Row="1" Grid.ColumnSpan="3">
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <Button x:Name="hold" Content="❚❚  Сценарій  F9" FontSize="13" ToolTip="Зупинити мишку, сценарій і суфлер (запис триває)"/>
        <Button x:Name="auto" Grid.Column="1" Content="Авто" FontSize="13" Padding="14,6" ToolTip="Авто-сценарій: кроки йдуть самі з паузою на фразу"/>
        <Button x:Name="gapM" Grid.Column="2" Style="{StaticResource Ghost}" Content="−" FontSize="16" ToolTip="Коротша пауза між кроками"/>
        <TextBlock x:Name="gapT" Grid.Column="3" Text="пауза 5 с" Foreground="#A1A1AA" FontSize="12.5" VerticalAlignment="Center"/>
        <Button x:Name="gapP" Grid.Column="4" Style="{StaticResource Ghost}" Content="+" FontSize="16" ToolTip="Довша пауза між кроками"/>
      </Grid>
    </Grid>

    <!-- record -->
    <Grid Grid.Row="6" Margin="11,4,11,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="150"/></Grid.ColumnDefinitions>
      <Button x:Name="main" Content="●  Почати запис" Height="76" FontSize="23" FontWeight="Bold" Background="#FF5A5A" ToolTip="F7"/>
      <Button x:Name="pause" Grid.Column="1" Content="❚❚  Пауза" Height="76" FontSize="15" ToolTip="F8"/>
    </Grid>

    <!-- prompt + discard -->
    <Grid Grid.Row="7" Margin="11,2,11,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <Button x:Name="prompt" Content="Копіювати промпт" FontSize="13" ToolTip="Текст дубля й промпт для монтажу в буфер"/>
      <Button x:Name="discard" Grid.Column="1" Style="{StaticResource Ghost}" Content="✖  Видалити запис" ToolTip="Зупинити й видалити поточний дубль без збереження"/>
    </Grid>

    <!-- hotkeys -->
    <Border Grid.Row="8" Background="#111113" Margin="0,6,0,0" Padding="16,8">
      <TextBlock x:Name="keys" FontSize="12.5" Foreground="#D6FF3D" TextWrapping="Wrap"
                 Text="F7 запис / стоп  ·  F8 пауза  ·  F9 мишка  ·  F10 далі  ·  F11 секція спочатку  ·  Alt+0…9 секція"/>
    </Border>
  </Grid>
  </Border>
</Window>
'@
$w = [Windows.Markup.XamlReader]::Parse($xaml)
$u = @{}; foreach ($m in [regex]::Matches($xaml, 'x:Name="(\w+)"')) { $n = $m.Groups[1].Value; if ($n -ne 'bd') { $u[$n] = $w.FindName($n) } }
$bc = New-Object Windows.Media.BrushConverter
$C = @{}; @{ bg = '#18181B'; card = '#27272A'; lime = '#D6FF3D'; red = '#FF5A5A'; amber = '#FFC850'; green = '#6EDC8C'; blue = '#2D64DC'; grey = '#A1A1AA'; dim = '#52525B'; white = '#FFFFFF'; black = '#000000' }.GetEnumerator() | ForEach-Object { $C[$_.Key] = $bc.ConvertFrom($_.Value) }

# taskbar icon: red dot on graphite
$dv = New-Object Windows.Media.DrawingVisual; $dc = $dv.RenderOpen()
$dc.DrawRoundedRectangle($C.bg, $null, (New-Object Windows.Rect 0, 0, 64, 64), 14, 14); $dc.DrawEllipse($C.red, $null, (New-Object Windows.Point 32, 32), 17, 17); $dc.Close()
$ico = New-Object Windows.Media.Imaging.RenderTargetBitmap 64, 64, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32); $ico.Render($dv); $w.Icon = $ico

# ---------- processes: never a console window ----------
function Spawn($file, $argline) {
  $si = New-Object Diagnostics.ProcessStartInfo $file, $argline
  $si.UseShellExecute = $false; $si.CreateNoWindow = $true
  [Diagnostics.Process]::Start($si)
}
# background ops: name -> process + callback(text), polled by the refresh timer, so the window never freezes.
# Output goes through a temp file, not a pipe: adb's daemon and the whisper job inherit pipes and would hold them open for good.
$script:ops = @{}
function Op($name, $cmd, $done) {
  $f = "$env:TEMP\screen-take\op-$name.txt"; Remove-Item $f -ErrorAction SilentlyContinue
  $p = Spawn powershell "-NoProfile -ExecutionPolicy Bypass -Command `"& { $cmd } *>&1 | Out-File -Encoding utf8 '$f'`""
  $script:ops[$name] = @{ p = $p; done = $done; f = $f }
}
function Busy($name) { $o = $script:ops[$name]; [bool]($o -and -not $o.p.HasExited) }
function PollOps {
  foreach ($k in @($script:ops.Keys)) {
    $o = $script:ops[$k]; if (-not $o.p.HasExited) { continue }
    $script:ops.Remove($k)
    $txt = if (Test-Path $o.f) { (Get-Content $o.f -Raw -Encoding UTF8) } else { '' }; $txt = "$txt".Trim()
    if ($o.done) { try { & $o.done $txt } catch { LogErr $_ } }
  }
}
function RecOp($op, $done) { Op "rec-$op" "& '$root\rec.ps1' $op" $done }

function TakeDir { if (Test-Path "$root\.state") { (Get-Content "$root\.state" -Raw).Trim() } }
# status straight from flag files: spawning rec.ps1 twice a second would be heavy
function Status { if (-not (Test-Path "$root\.ffpid")) { return 'idle' }; if (Test-Path "$(TakeDir)\.pause") { 'paused' } else { 'recording' } }
function Info($text, $brush = $C.grey) { $u.info.Text = $text; $u.info.Foreground = $brush }
function Starting { Busy 'start' }

# ---------- window: side monitor, drag, pin ----------
$side = [Windows.Forms.Screen]::AllScreens | Where-Object { -not $_.Primary } | Select-Object -First 1
if (-not $side) { $side = [Windows.Forms.Screen]::PrimaryScreen }
$wa = $side.WorkingArea
$w.Add_SourceInitialized({
  $m = [Windows.PresentationSource]::FromVisual($w).CompositionTarget.TransformFromDevice
  $tl = $m.Transform((New-Object Windows.Point ($wa.Left + 30), ($wa.Top + 30))); $sz = $m.Transform((New-Object Windows.Point $wa.Width, $wa.Height))
  $w.Left = $tl.X; $w.Top = $tl.Y; $w.Height = [Math]::Min(960, $sz.Y - 60)
})
$u.hdr.Add_MouseLeftButtonDown({ $w.DragMove() })
$u.closeb.Add_Click({ $w.Close() })
$u.minb.Add_Click({ $w.WindowState = 'Minimized' })
$u.pin.Add_Click({ $w.Topmost = -not $w.Topmost; $u.pin.Opacity = if ($w.Topmost) { 1 } else { 0.4 }; $u.pin.ToolTip = "Поверх усіх вікон: $(if ($w.Topmost) { 'так' } else { 'ні' })" })
$u.help.Add_Click({
  [Windows.MessageBox]::Show($w, @"
Гарячі клавіші (працюють, навіть коли пульт не у фокусі):
  F7    почати запис / зупинити й зберегти
  F8    пауза / продовжити
  F9    зупинити мишку, сценарій і суфлер (запис триває); ще раз = далі
  F10   наступний крок сценарію
  F11   перечитати поточну секцію суфлера
  Alt+0…9   перейти на секцію N (без мишки)

Пристрої (кольорові чипи):
  Камера    клік = вікно з кадром (ще раз = закрити)
  Мікрофон  клік = тест 3 с з рівнем
  Телефон   сам перевіряється; клік = перепідключити, далі QR

Говори, коли всі три чипи запису зелені й пройшов відлік «Говори!».
"@, 'Запис: підказки') | Out-Null
})

# ---------- scenes: folders in public/ideas with beats.txt or prompter.txt; choice goes to .state ----------
$ideas = (Resolve-Path "$root\..\..\..\public\ideas").Path
function Scenes { Get-ChildItem $ideas -Directory | Where-Object { (Test-Path "$($_.FullName)\beats.txt") -or (Test-Path "$($_.FullName)\prompter.txt") } | Sort-Object LastWriteTime -Descending | ForEach-Object Name }
function SetScene($name) {
  if ((Status) -ne 'idle' -or (Starting)) { return }
  Set-Content "$root\.state" "$ideas\$name"; $script:pfile = $null
}
$first = @(Scenes); $cur = if (TakeDir) { Split-Path (TakeDir) -Leaf }
if ((-not $cur -or $first -notcontains $cur) -and $first.Count) { SetScene $first[0] }
$u.scene.Add_Click({
  if ((Status) -ne 'idle' -or (Starting)) { return }
  $cm = New-Object Windows.Controls.ContextMenu; $cm.MaxHeight = 560; $cm.Background = $C.card; $cm.Foreground = $C.white
  foreach ($s in Scenes) {
    $mi = New-Object Windows.Controls.MenuItem; $tb = New-Object Windows.Controls.TextBlock; $tb.Text = $s; $mi.Header = $tb; $mi.Tag = $s
    $mi.Foreground = $C.white; $mi.FontSize = 14; $mi.Add_Click({ param($sender) SetScene $sender.Tag }); [void]$cm.Items.Add($mi)
  }
  $cm.PlacementTarget = $u.scene; $cm.Placement = 'Bottom'; $cm.IsOpen = $true
})
# "+ Нова": new idea folder with an empty prompter.txt, selected at once and opened in Notepad (the prompter reloads on save).
# Name: latin slug if any, else "idea"; the date prefix keeps folders unique and sorted.
$u.newScene.Add_Click({
  if ((Status) -ne 'idle') { return }
  $name = [Microsoft.VisualBasic.Interaction]::InputBox('Назва нового відео (латиницею, напр. ai-agent-30s):', 'Нова ідея', '')
  if (-not $name.Trim()) { return }
  $slug = ($name.ToLower() -replace '[^a-z0-9]+', '-').Trim('-'); if (-not $slug) { $slug = 'idea' }
  $id = "$(Get-Date -Format 'yyyy-MM-dd')-$slug"; $n = 2; while (Test-Path "$ideas\$id") { $id = "$(Get-Date -Format 'yyyy-MM-dd')-$slug-$n"; $n++ }
  New-Item -ItemType Directory "$ideas\$id" | Out-Null
  Set-Content "$ideas\$id\prompter.txt" "## 0 · $($name.Trim())`n`n(текст суфлера: секції ## 1, ## 2 … = кроки «Далі»)`n" -Encoding UTF8
  SetScene $id; Start-Process notepad.exe "$ideas\$id\prompter.txt"
})
$u.dir.Add_Click({ $d = TakeDir; if ($d -and (Test-Path $d)) { Start-Process explorer.exe $d } })

# ---------- devices ----------
$script:phone = $null; $script:serial = $null; $script:phoneAt = [datetime]::MinValue; $script:mic = $null; $script:micMax = -99; $script:prev = $null
function CheckPhone([switch]$qrIfMissing) {
  if (Busy 'phone') { return }
  $script:phone = 'checking'; $script:phoneAt = Get-Date
  $script:qr = [bool]$qrIfMissing
  Op 'phone' "& '$PSCommandPath' -check phone" {
    param($t)
    if ($t -match '^ok (\S+)') { $script:phone = 'ok'; $script:serial = $Matches[1] } else { $script:phone = 'no'; $script:serial = $null }
    $script:phoneAt = Get-Date
    if ($script:phone -eq 'no' -and $script:qr) { Info 'телефон не знайдено: відкриваю QR. Телефон: Налагодження через Wi-Fi → Підключити за QR-кодом' $C.amber; Spawn powershell "-NoProfile -STA -ExecutionPolicy Bypass -File `"$root\pair-qr.ps1`"" | Out-Null }
    elseif ($script:qr) { Info "телефон підключено ($($script:serial)), камера 1080p" $C.green }
  }
}
function WavPeak($path) {
  $wv = Get-Item $path -ErrorAction SilentlyContinue; if (-not $wv -or $wv.Length -lt 30000) { return $null }
  try { $fs = [IO.File]::Open($wv.FullName, 'Open', 'Read', 'ReadWrite'); $n = 24000; $fs.Seek(-$n, 'End') | Out-Null; $b = New-Object byte[] $n; $fs.Read($b, 0, $n) | Out-Null; $fs.Close() } catch { return $null }
  $pk = 1; for ($i = 0; $i -lt $n; $i += 8) { $s = [Math]::Abs([int][BitConverter]::ToInt16($b, $i)); if ($s -gt $pk) { $pk = $s } }
  20 * [Math]::Log10($pk / 32768)
}
function Meter($db) {
  if ($null -eq $db) { $u.meter.Visibility = 'Collapsed'; return }
  $u.meter.Visibility = 'Visible'
  $u.meterFill.Width = [Math]::Max(0, [Math]::Min(1, ($db + 50) / 50)) * $u.meter.ActualWidth
  $u.meterFill.Background = if ($db -gt -1) { $C.red } elseif ($db -lt -40) { $C.dim } else { $C.green }
}
function MicTest {
  if ((Status) -ne 'idle' -or (Busy 'mic')) { return }
  $script:mic = 'testing'; $script:micMax = -99; Info "скажи щось у мікрофон (3 с)…  $($cfg.mic)" $C.white
  Op 'mic' "& '$PSCommandPath' -check mic" {
    param($t)
    $v = $script:micMax
    if ($t -ne 'ok') { $script:mic = 'bad'; Info "✖ мікрофон «$($cfg.mic)» не знайдено: перевір USB або назву в config.json" $C.red }
    elseif ($v -lt -30) { $script:mic = 'warn'; Info ("мікрофон: пік {0:N0} dB, тихо: ближче до мікрофона" -f $v) $C.amber }
    elseif ($v -gt -1) { $script:mic = 'warn'; Info ("мікрофон: пік {0:N0} dB, зашкалює: тихіше" -f $v) $C.amber }
    else { $script:mic = 'ok'; Info ("✔ мікрофон: пік {0:N0} dB, рівень добрий" -f $v) $C.green }
    Meter $null
  }
}
# camera preview without recording: the same phone camera as the take, next to the panel (scrcpy); no phone -> Windows virtual camera
function Previewing { [bool]($script:prev -and -not $script:prev.HasExited) }
function StopPreview { if (Previewing) { $script:prev.CloseMainWindow() | Out-Null; if (-not $script:prev.WaitForExit(1500)) { $script:prev.Kill() } }; $script:prev = $null }
function TogglePreview {
  if (Previewing) { StopPreview; Info 'превʼю камери закрито'; return }
  if ((Status) -ne 'idle' -or (Starting)) { Info 'під час запису кадр уже у вікні «Камера»'; return }
  $px = $wa.Left + 660; $py = $wa.Top + 60
  if ($script:phone -eq 'ok') {
    $script:prev = Spawn scrcpy "-s $($script:serial) --video-source=camera --camera-facing=$($cfg.cameraFacing) --camera-size=$($cfg.cameraSize) --camera-fps=$($cfg.cameraFps) --no-audio --no-control --window-title=Камера --window-x=$px --window-y=$py --window-width=$($cfg.previewWidth) --always-on-top"
    Info 'кадр камери у вікні «Камера» праворуч; клік по чипу Камера закриє' $C.green
  } else {
    $script:prev = Spawn ffplay "-hide_banner -loglevel error -f dshow -i video=`"$($cfg.fallbackCamera)`" -window_title Камера -left $px -top $py -x $($cfg.previewWidth) -y $([int]($cfg.previewWidth * 9 / 16)) -alwaysontop"
    Info 'телефон не підключено: це запасна камера (720p). Клік по «Телефон», щоб підключити' $C.amber
  }
}
$u.chCam.Add_MouseLeftButtonUp({ TogglePreview })
$u.chMic.Add_MouseLeftButtonUp({ MicTest })
$u.chPhone.Add_MouseLeftButtonUp({ if ((Status) -eq 'idle') { Info 'шукаю телефон…'; CheckPhone -qrIfMissing } })
function Chip($dot, $txt, $brush, $text) { $u[$dot].Fill = $brush; $u[$txt].Text = $text }

# ---------- teleprompter: <take dir>\prompter.txt, sections "## N" follow the beats ----------
$script:set = if (Test-Path "$root\.panel.json") { Get-Content "$root\.panel.json" -Raw | ConvertFrom-Json } else { [pscustomobject]@{ font = 22; speed = 0.8; auto = $false; gap = 5 } }
$script:font = [int]$script:set.font; $script:speed = [double]$script:set.speed
$script:gap = if ($null -ne $script:set.gap) { [int]$script:set.gap } else { 5 }; $script:auto = [bool]$script:set.auto
function SaveSet { [pscustomobject]@{ font = $script:font; speed = $script:speed; auto = $script:auto; gap = $script:gap } | ConvertTo-Json | Set-Content "$root\.panel.json" }
$script:playing = $false; $script:py = 0.0; $script:pfile = $null; $script:pmtime = $null; $script:heads = @(); $script:lastBody = $null
function AddBody($text) {
  if (-not $text.Trim()) { return }
  $t = New-Object Windows.Controls.TextBlock; $t.Text = $text.Trim("`n"); $t.TextWrapping = 'Wrap'; $t.Foreground = $C.white
  $t.FontSize = $script:font; $t.FontWeight = 'Bold'; $t.LineHeight = $script:font * 1.35; $t.Margin = '0,2,0,6'
  [void]$u.doc.Children.Add($t); $script:lastBody = $t
}
function LoadPrompter([switch]$force) {
  $d = TakeDir; $p = if ($d) { "$d\prompter.txt" }
  if (-not $p -or -not (Test-Path $p)) { if ($script:pfile -ne 'none') { $u.doc.Children.Clear(); $script:heads = @(); AddBody "`n(немає prompter.txt у папці сцени)"; $script:pfile = 'none' }; return }
  $m = (Get-Item $p).LastWriteTime
  if (-not $force -and $p -eq $script:pfile -and $m -eq $script:pmtime) { return }
  $script:pfile = $p; $script:pmtime = $m
  $u.doc.Children.Clear(); $script:heads = New-Object Collections.ArrayList; $script:lastBody = $null; $buf = New-Object Collections.ArrayList
  foreach ($line in (Get-Content $p -Encoding UTF8)) {
    if ($line -match '^## ') {
      AddBody ($buf -join "`n"); $buf.Clear()
      $h = New-Object Windows.Controls.TextBlock; $h.Text = $line.Substring(3); $h.Foreground = $C.lime; $h.FontSize = 15; $h.FontWeight = 'Bold'; $h.Margin = '0,16,0,4'; $h.TextWrapping = 'Wrap'
      [void]$u.doc.Children.Add($h); [void]$script:heads.Add($h)
    } else { [void]$buf.Add($line) }
  }
  AddBody ($buf -join "`n")
  $sp = New-Object Windows.Controls.Border; $sp.Height = [Math]::Max(400, $u.sv.ActualHeight); [void]$u.doc.Children.Add($sp)   # room to bring the last section to the top
  $u.sv.ScrollToVerticalOffset(0); $script:py = 0
}
function Y($el) { $el.TranslatePoint((New-Object Windows.Point 0, 0), $u.doc).Y }
function JumpTo($k) {   # k = heading index (0 = intro, last = outro)
  if ($k -ge $script:heads.Count) { return }
  $u.doc.UpdateLayout(); $script:py = [Math]::Max(0, (Y $script:heads[$k]) - 10); $u.sv.ScrollToVerticalOffset($script:py)
}
function SetPlaying($on) { $script:playing = $on; $script:py = $u.sv.VerticalOffset; $u.play.Content = if ($on) { '❚❚  Суфлер' } else { '▶  Суфлер' } }
function RestartSection { JumpTo (BeatIdx); SetPlaying $true; $script:py = $u.sv.VerticalOffset }   # F11
function GoSection($n) {   # Alt+N: pointer and prompter to section N without running any mouse beat
  if ($script:job -and -not $script:job.HasExited) { return }
  if ($n -ge $script:heads.Count -or -not (TakeDir)) { return }
  Set-Content "$(TakeDir)\.beat" $n; JumpTo $n; SetPlaying $true; $script:py = $u.sv.VerticalOffset
}
function SpeedText { $u.speedT.Text = "швидкість {0:N1}" -f $script:speed; $u.fontT.Text = "$($script:font)" }
$u.play.Add_Click({ SetPlaying (-not $script:playing) })
$u.slow.Add_Click({ $script:speed = [Math]::Max(0, [Math]::Round($script:speed - 0.2, 1)); SpeedText; SaveSet })
$u.fast.Add_Click({ $script:speed = [Math]::Min(6, [Math]::Round($script:speed + 0.2, 1)); SpeedText; SaveSet })
$u.fm.Add_Click({ $script:font = [Math]::Max(14, $script:font - 2); LoadPrompter -force; JumpTo (BeatIdx); SpeedText; SaveSet })
$u.fp.Add_Click({ $script:font = [Math]::Min(48, $script:font + 2); LoadPrompter -force; JumpTo (BeatIdx); SpeedText; SaveSet })

# ---------- beats: <take dir>\beats.txt, "Назва | do.ps1 cmd | cmd ..." ----------
$script:job = $null
function Beats { $d = TakeDir; if ($d -and (Test-Path "$d\beats.txt")) { @(Get-Content "$d\beats.txt" -Encoding UTF8 | Where-Object { $_.Trim() -and -not $_.StartsWith('#') -and -not $_.StartsWith('@') }) } else { @() } }
function BeatIdx { $p = "$(TakeDir)\.beat"; if (Test-Path $p) { [int](Get-Content $p) } else { 0 } }
function Steps { [Math]::Max((Beats).Count, [Math]::Max(0, $script:heads.Count - 1)) }   # beats, plus text-only sections at the end
function DoPs($first, $line) { $parts = ($line -split '\|' | Select-Object -Skip 1 | ForEach-Object { '"' + $_.Trim() + '"' }) -join ' '; Spawn powershell "-NoProfile -ExecutionPolicy Bypass -File `"$root\do.ps1`" $first $parts" }
function StartBeat($i) { $all = Beats; if ($i -lt 0 -or $i -ge $all.Count) { return }; $script:job = DoPs "`"mark beat $($i + 1)`"" $all[$i] }
function JobRunning { [bool]($script:job -and -not $script:job.HasExited) }
function RunNext {
  if (JobRunning) { return }
  $i = BeatIdx; if ($i -ge (Steps)) { return }
  Set-Content "$(TakeDir)\.beat" ($i + 1); JumpTo ($i + 1); StartBeat $i
}
$u.next.Add_Click({ RunNext })
# back: only moves the beat pointer and the prompter (nothing on screen is undone), to redo a step or reread a section
$u.back.Add_Click({ if (JobRunning) { return }; $i = BeatIdx; if ($i -le 0) { return }; Set-Content "$(TakeDir)\.beat" ($i - 1); JumpTo ($i - 1) })
# retake: log a marker (for cutting later), reread the current section, run the current beat's mouse again; the recording keeps going
$script:retakes = 0
$u.retake.Add_Click({
  $d = TakeDir; if (-not $d -or (Status) -ne 'recording' -or (JobRunning)) { return }
  $i = BeatIdx; $script:retakes++
  Add-Content "$d\log.txt" "retake $i $([DateTimeOffset]::Now.ToUnixTimeMilliseconds())" -Encoding UTF8 -ErrorAction SilentlyContinue
  JumpTo $i; StartBeat ($i - 1)
})
# F9 hold: do.ps1 freezes mid-move while <take>\.hold exists; prompter and auto steps wait too
function Holding { $d = TakeDir; [bool]($d -and (Test-Path "$d\.hold")) }
function ToggleHold {
  $d = TakeDir; if (-not $d) { return }
  if (Holding) { Remove-Item "$d\.hold"; SetPlaying $script:wasPlaying; $script:autoNext = (Get-Date).AddSeconds(1.5); Add-Content "$d\log.txt" "hold_end $([DateTimeOffset]::Now.ToUnixTimeMilliseconds())" -Encoding UTF8 -ErrorAction SilentlyContinue }
  else { New-Item "$d\.hold" -ItemType File -Force | Out-Null; $script:wasPlaying = $script:playing; SetPlaying $false; Add-Content "$d\log.txt" "hold $([DateTimeOffset]::Now.ToUnixTimeMilliseconds())" -Encoding UTF8 -ErrorAction SilentlyContinue }
}
$u.hold.Add_Click({ ToggleHold })
function AutoText { $u.gapT.Text = "пауза $($script:gap) с"; $u.auto.Content = if ($script:auto) { '✓  Авто' } else { 'Авто' }; $u.auto.Background = if ($script:auto) { $C.lime } else { $C.card }; $u.auto.Foreground = if ($script:auto) { $C.black } else { $C.white } }
$u.auto.Add_Click({ $script:auto = -not $script:auto; AutoText; SaveSet })
$u.gapM.Add_Click({ $script:gap = [Math]::Max(1, $script:gap - 1); AutoText; SaveSet })
$u.gapP.Add_Click({ $script:gap = [Math]::Min(30, $script:gap + 1); AutoText; SaveSet })
$script:autoNext = $null

# ---------- record ----------
function StartRec {
  $d = TakeDir; if (-not $d -or (Status) -ne 'idle' -or (Starting) -or (Busy 'rec-stop') -or (Busy 'rec-discard')) { return }
  StopPreview   # the phone camera can only feed one scrcpy
  Info 'запускаю камеру, екран і мікрофон…' $C.white
  Op 'start' "& '$root\rec.ps1' start '$(Split-Path $d -Leaf)'" { param($t) if ($t -match 'already recording|Exception|error') { Info "не стартувало: $(($t -split "`n")[0])" $C.red } }
}
function StopRec {
  if ((Status) -eq 'idle' -or (Busy 'rec-stop')) { return }
  SetPlaying $false; Info 'зберігаю дубль…' $C.amber
  RecOp stop { param($t) $first = ($t -split "`n")[0]; if ($first) { Info "✔ $first" $C.green } else { Info 'дубль збережено' $C.green }; if (TakeDir) { Start-Process explorer.exe (TakeDir) } }   # open the take folder right away
}
function TogglePause { switch (Status) { 'recording' { SetPlaying $false; RecOp pause $null } 'paused' { RecOp resume $null } } }
$u.main.Add_Click({ if ((Status) -eq 'idle') { StartRec } else { StopRec } })
$u.pause.Add_Click({ TogglePause })
$u.discard.Add_Click({
  if ((Status) -eq 'idle') { return }
  if ([Windows.MessageBox]::Show($w, 'Зупинити й видалити цей запис без збереження?', 'Запис', 'YesNo', 'Warning') -ne 'Yes') { return }
  SetPlaying $false; Info 'видаляю запис…' $C.amber
  RecOp discard { Info 'запис видалено' $C.amber }
})
$u.prompt.Add_Click({ $p = Get-ChildItem "$(TakeDir)\take-*.prompt.md" -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1; if ($p) { [Windows.Clipboard]::SetText((Get-Content $p.FullName -Raw -Encoding UTF8)); $u.prompt.Content = '✔  Скопійовано'; $script:copied = $p.Name } })

# ---------- timers ----------
$script:cdStart = $null; $script:ready = $false
$scroll = New-Object Windows.Threading.DispatcherTimer; $scroll.Interval = [TimeSpan]::FromMilliseconds(30)
$scroll.Add_Tick({ try {
  if ($script:cdStart) {   # 3-2-1 «Говори!» once every recorder is up; the prompter rolls on «Говори!»
    $e = ((Get-Date) - $script:cdStart).TotalSeconds
    if ($e -lt 3) { $u.cdText.FontSize = 130; $u.cdText.Text = [string](3 - [int][Math]::Floor($e)); $u.cd.Visibility = 'Visible' }
    elseif ($e -lt 3.8) { $u.cdText.FontSize = 72; $u.cdText.Text = 'Говори!' }
    else { $u.cd.Visibility = 'Collapsed'; $script:cdStart = $null; $script:autoNext = (Get-Date).AddSeconds($script:gap); SetPlaying $true }
  }
  if ([HK]::Last) {
    $k = [HK]::Last; [HK]::Last = 0
    switch ($k) {
      1 { ToggleHold } 2 { if ((Status) -eq 'recording' -and -not (Holding)) { RunNext } } 3 { RestartSection }
      4 { if ((Status) -eq 'idle') { StartRec } elseif (-not (Starting)) { StopRec } } 5 { TogglePause }
      default { if ($k -ge 10 -and $k -le 19) { GoSection ($k - 10) } }
    }
  }
  if ($script:playing) {
    # the prompter stops when the next section heading reaches the bottom: the next section starts only on «Далі»
    $vh = $u.sv.ViewportHeight; $off = $u.sv.VerticalOffset; $nx = (BeatIdx) + 1
    $stop = if ($nx -lt $script:heads.Count) { ((Y $script:heads[$nx]) - $off) -lt ($vh - 40) } elseif ($script:lastBody) { ((Y $script:lastBody) + $script:lastBody.ActualHeight - $off) -lt ($vh - 30) } else { $true }
    if (-not $stop) { $script:py = [Math]::Min($u.sv.ScrollableHeight, $script:py + $script:speed); $u.sv.ScrollToVerticalOffset($script:py) }
  }
  # auto: next beat when the previous one finished and the speaking gap passed
  if ($script:job -and $script:job.HasExited) { $script:job = $null; $script:autoNext = (Get-Date).AddSeconds($script:gap) }
  if ($script:auto -and $script:autoNext -and -not $script:cdStart -and (Get-Date) -ge $script:autoNext -and (Status) -eq 'recording' -and -not (Holding) -and -not $script:job) { $script:autoNext = $null; RunNext }
  if ((Busy 'mic')) { $db = WavPeak "$env:TEMP\screen-take\mictest.wav"; if ($null -ne $db) { $script:micMax = [Math]::Max($script:micMax, $db); Meter $db } }
} catch { LogErr $_ } })
# mouse wheel scrolls the prompter by hand; keep the auto-scroll position in step
$u.sv.Add_ScrollChanged({ if (-not $script:playing) { $script:py = $u.sv.VerticalOffset } })

$script:t0 = $null; $script:acc = [TimeSpan]::Zero
function Refresh {
  PollOps; LoadPrompter
  $d = TakeDir; $s = Status; $starting = Starting; $stopping = (Busy 'rec-stop') -or (Busy 'rec-discard')
  $u.scene.Content = if ($d) { "🎬  $(Split-Path $d -Leaf)  ▾" } else { 'вибери сцену ▾' }
  $u.scene.IsEnabled = $u.newScene.IsEnabled = ($s -eq 'idle') -and -not $starting
  # phone: re-check by itself every 10 s while idle (30 s while missing: the fallback port scan takes ~7 s) (rec.ps1 owns adb during a take)
  if ($s -eq 'idle' -and -not $starting -and -not (Previewing) -and ((Get-Date) - $script:phoneAt).TotalSeconds -gt $(if ($script:phone -eq 'ok') { 10 } else { 30 })) { CheckPhone }
  $hold = Holding; $u.hold.Content = if ($hold) { '▶  Продовжити  F9' } else { '❚❚  Сценарій  F9' }; $u.hold.Background = if ($hold) { $C.amber } else { $C.card }; $u.hold.Foreground = if ($hold) { $C.black } else { $C.white }
  # chips: during a take green = recorder process alive
  $live = @{}; if ($d -and (Test-Path "$d\.procs")) { Get-Content "$d\.procs" | ForEach-Object { $k, $id = "$_" -split ' '; if ($k -and $id -and (Get-Process -Id $id -ErrorAction SilentlyContinue)) { $live[$k] = $true } } }
  if ($s -eq 'idle') {
    Chip dScreen tScreen $C.dim 'Екран'
    if (Previewing) { Chip dCam tCam $C.lime 'Камера ●' } else { Chip dCam tCam $C.dim 'Камера' }
    switch ($script:mic) { 'ok' { Chip dMic tMic $C.green 'Мікрофон' } 'warn' { Chip dMic tMic $C.amber 'Мікрофон' } 'bad' { Chip dMic tMic $C.red 'Мікрофон' } 'testing' { Chip dMic tMic $C.white 'Слухаю…' } default { Chip dMic tMic $C.dim 'Мікрофон' } }
  } else {
    $rec = if ($s -eq 'paused') { $C.amber } else { $C.red }
    foreach ($k in 'screen', 'cam', 'mic') { $n = @{ screen = 'Screen'; cam = 'Cam'; mic = 'Mic' }[$k]; $t = @{ screen = 'Екран'; cam = 'Камера'; mic = 'Мікрофон' }[$k]; Chip "d$n" "t$n" $(if ($live[$k]) { $C.green } else { $rec }) $t }
  }
  switch ($script:phone) { 'ok' { Chip dPhone tPhone $C.green 'Телефон' } 'no' { Chip dPhone tPhone $C.red 'Телефон ✖' } 'checking' { if ($u.dPhone.Fill -eq $C.dim) { Chip dPhone tPhone $C.amber 'Телефон…' } } default { Chip dPhone tPhone $C.dim 'Телефон' } }
  if ($s -eq 'idle' -and $script:phone -eq 'no' -and -not $u.info.Text) { Info 'телефон не підключено: запис піде з запасної камери 720p. Клік по «Телефон»' $C.amber }

  $isReady = ($s -eq 'recording') -and $live.Count -gt 0 -and -not $starting
  if ($isReady -and -not $script:ready) {
    $script:cdStart = Get-Date; $script:retakes = 0; SetPlaying $false; JumpTo 0   # new take: counters and prompter back to the start
    # optional "@start | do.ps1 cmd | ..." in beats.txt: set the stage (e.g. front Google Chrome) before Vadim speaks
    $pre = if ($d -and (Test-Path "$d\beats.txt")) { Get-Content "$d\beats.txt" -Encoding UTF8 | Where-Object { $_.StartsWith('@start') } | Select-Object -First 1 }
    if ($pre -and -not (Test-Path "$d\.beat")) { DoPs '' $pre | Out-Null }
    Info 'запис іде' $C.green
  }; $script:ready = $isReady

  if ($s -eq 'recording') {
    $mw = Get-ChildItem "$d\mic-*.wav" -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
    $db = if ($mw) { WavPeak $mw.FullName }; Meter $db
    if ($null -ne $db) { Info ("мікрофон  {0:N0} dB" -f $db) $(if ($db -gt -1) { $C.red } elseif ($db -lt -40) { $C.grey } else { $C.green }) }
    if (-not $script:t0) { $script:t0 = Get-Date }
    $u.state.Text = "●  ЗАПИС  {0:mm\:ss}" -f ($script:acc + ((Get-Date) - $script:t0)); $u.state.Foreground = $C.white; $u.pill.Background = $C.red
  } elseif ($s -eq 'paused') {
    if ($script:t0) { $script:acc += (Get-Date) - $script:t0; $script:t0 = $null }
    if (-not (Busy 'mic')) { Meter $null }; if ($u.info.Text -like 'мікрофон  *') { Info 'пауза: запис стоїть, F8 або «Продовжити»' $C.amber }
    $u.state.Text = "❚❚  ПАУЗА  {0:mm\:ss}" -f $script:acc; $u.state.Foreground = $C.black; $u.pill.Background = $C.amber
  } else {
    $script:t0 = $null; $script:acc = [TimeSpan]::Zero
    if (-not (Busy 'mic')) { Meter $null }
    $u.state.Text = if ($stopping) { 'Зберігаю…' } elseif ($starting) { 'Запускаю…' } else { 'Готово до запису' }
    $u.state.Foreground = if ($stopping -or $starting) { $C.black } else { $C.grey }; $u.pill.Background = if ($stopping -or $starting) { $C.amber } else { $C.card }
  }
  # main = start / stop & save, pause = pause / resume
  if ($starting) { $u.main.Content = 'Запускаю камеру…'; $u.main.IsEnabled = $false }
  elseif ($stopping) { $u.main.Content = 'Зберігаю…'; $u.main.IsEnabled = $false; $u.main.Background = $C.card }
  elseif ($s -eq 'idle') { $u.main.Content = '●  Почати запис'; $u.main.IsEnabled = [bool]$d; $u.main.Background = $C.red; $u.main.Foreground = $C.white }
  else { $u.main.Content = '■  Зупинити й зберегти'; $u.main.IsEnabled = $true; $u.main.Background = $C.lime; $u.main.Foreground = $C.black }
  $u.pause.IsEnabled = ($s -ne 'idle') -and -not $starting -and -not $stopping
  if ($s -eq 'paused') { $u.pause.Content = '▶  Продовжити'; $u.pause.Background = $C.green; $u.pause.Foreground = $C.black } else { $u.pause.Content = '❚❚  Пауза'; $u.pause.Background = $C.card; $u.pause.Foreground = $C.white }
  $u.discard.IsEnabled = ($s -ne 'idle') -and -not $stopping; $u.discard.Foreground = if ($u.discard.IsEnabled) { $C.red } else { $C.dim }
  # prompt: newest take has a .prompt.md -> copy; take without it yet -> whisper still running
  $lastTake = Get-ChildItem "$d\take-*.mp4" -ErrorAction SilentlyContinue | Where-Object Name -notlike '*-cam.mp4' | Sort-Object Name | Select-Object -Last 1
  if (-not $lastTake) { $u.prompt.Content = 'Копіювати промпт'; $u.prompt.IsEnabled = $false }
  elseif (Test-Path ($lastTake.FullName -replace '\.mp4$', '.prompt.md')) { if ($script:copied -ne ($lastTake.BaseName + '.prompt.md')) { $u.prompt.Content = "Копіювати промпт  ·  $($lastTake.BaseName)" }; $u.prompt.IsEnabled = $true }
  else { $u.prompt.Content = 'текст дубля пишеться…'; $u.prompt.IsEnabled = $false }
  # scenario buttons
  $all = Beats; $i = BeatIdx; $busyJob = JobRunning; $steps = Steps
  $u.back.IsEnabled = ($i -gt 0) -and -not $busyJob -and ($s -ne 'idle'); $u.back.Content = "◀ Назад`n$i/$steps"
  $u.retake.IsEnabled = ($s -eq 'recording') -and -not $busyJob; $u.retake.Content = "↻ Дубль`n$($script:retakes + 1)"
  $u.hold.IsEnabled = [bool]$d
  if ($busyJob) { $u.next.Content = '…виконую'; $u.next.IsEnabled = $false }
  elseif ($steps -eq 0) { $u.next.Content = 'немає кроків (beats.txt)'; $u.next.IsEnabled = $false; $u.next.Background = $C.card }
  elseif ($i -ge $steps) { $u.next.Content = '✔  Сцена пройдена'; $u.next.IsEnabled = $false; $u.next.Background = $C.card }
  else { $nm = if ($i -lt $all.Count) { ($all[$i] -split '\|')[0].Trim() } elseif ($i + 1 -lt $script:heads.Count) { $script:heads[$i + 1].Text } else { '' }; $u.next.Content = "Далі ▶   $($i + 1)/$steps`n$nm"; $u.next.IsEnabled = $true; $u.next.Background = $C.blue }
}
$timer = New-Object Windows.Threading.DispatcherTimer; $timer.Interval = [TimeSpan]::FromMilliseconds(500)
$timer.Add_Tick({ try { Refresh } catch { LogErr $_ } })

$w.Add_Loaded({
  # started hidden (old launchers pass -WindowStyle Hidden): make sure the window shows
  $h = (New-Object Windows.Interop.WindowInteropHelper $w).Handle; [SW]::ShowWindow($h, 5) | Out-Null
  SpeedText; AutoText; LoadPrompter -force; try { Refresh } catch { LogErr $_ }; $scroll.Start(); $timer.Start()
})
$w.Add_Closing({ StopPreview; $scroll.Stop(); $timer.Stop() })
$w.Dispatcher.Add_UnhandledException({ LogErr $_.Exception; $_.Handled = $true })
$w.ShowDialog() | Out-Null
$mtx.ReleaseMutex()
