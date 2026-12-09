using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Microsoft.Win32;
using ProjZ.Client.Connections;
using ProjZ.Client.Protocol;
using ProjZ.Client.ViewModels;

namespace ProjZ.Client;

public partial class MainWindow : Window
{
    private const string AutomaticPlatformVersion = "8.3";
    private readonly WorkspaceViewModel _model = new();
    private readonly ConnectionSettingsStore _settingsStore;
    private readonly CancellationTokenSource _closing = new();
    private readonly DispatcherTimer _pollTimer = new() { Interval = TimeSpan.FromSeconds(3) };
    private readonly Dictionary<Guid, ControlRequest<ProfileParameters>> _pendingStarts = [];
    private ConnectionSettings? _savedSettings;
    private string[] _platformPackages = [];
    private DeploymentStatus? _deployment;
    private SshSession? _session;
    private string? _detectedPlatformVersion;
    private string? _detectedUbuntuTimeZone;
    private bool _automaticTimeZone = true;
    private bool _settingTimeZone;
    private ControlClient? _control;
    private bool _busy, _polling;
    private bool _loadingProfiles;
    private Guid? _selectedId;
    private Guid? _historyProfile;
    private HistoryPlan? _savedHistoryPlan;
    private (HistoryParameters Input, HistoryPlanResult Result)? _historyCheck;
    private ControlRequest<HistoryParameters>? _pendingHistoryConfirmation;
    private Guid? _journalProfile;
    private DateOnly? _journalDay;
    private long _journalCursor;
    private readonly Queue<LogEntry> _journalEntries = new();

    public MainWindow()
    {
        InitializeComponent(); DataContext = _model;
        Height = Math.Min(900, SystemParameters.WorkArea.Height - 20);
        Width = Math.Min(1180, SystemParameters.WorkArea.Width - 20);
        SizeChanged += (_, _) => UpdateLayoutForViewport();
        UpdateLayoutForViewport();
        _settingsStore = new(ClientErrorLog.SettingsDirectory);
        try { _savedSettings = _settingsStore.Load(); }
        catch (Exception error) when (error is IOException or System.Text.Json.JsonException) { _model.Message = "Не удалось прочитать настройки. Заполните подключение заново."; }
        if (_savedSettings is not null)
        {
            HostBox.Text = _savedSettings.Host; PortBox.Text = _savedSettings.Port.ToString(CultureInfo.InvariantCulture);
            UserBox.Text = _savedSettings.User; UseKeyBox.IsChecked = _savedSettings.UseKey; KeyPathBox.Text = _savedSettings.KeyPath;
            _selectedId = _savedSettings.LastProfileId;
        }
        var savedTools = _savedSettings?.ToolsDirectory;
        ToolsBox.Text = Directory.Exists(savedTools) ? savedTools : Path.Combine(AppContext.BaseDirectory, "server-tools");
        var offline = Path.Combine(AppContext.BaseDirectory, "server-offline", "ubuntu-24.04-amd64");
        if (File.Exists(Path.Combine(offline, "manifest.tsv"))) OfflineDirectoryBox.Text = offline;
        SourceBox.TextChanged += (_, _) => ApplySuggestedTimeZone();
        TimeZoneBox.TextChanged += (_, _) => { if (!_settingTimeZone) _automaticTimeZone = false; };
        ApplySuggestedTimeZone();
        _pollTimer.Tick += async (_, _) => await PollAsync(); _pollTimer.Start();
        UpdateWizard();
        Closed += (_, _) => { _pollTimer.Stop(); _closing.Cancel(); Disconnect(); };
    }
    private void UpdateLayoutForViewport()
    {
        var width = ActualWidth > 0 ? ActualWidth : Width;
        var height = ActualHeight > 0 ? ActualHeight : Height;
        var compact = width < 820;
        WorkspaceGrid.Margin = new(compact ? 8 : 14);
        HeaderPanel.Padding = new(compact ? 12 : 20, compact ? 6 : 10, compact ? 12 : 20, compact ? 6 : 10);
        JournalRow.Height = new(height < 520 ? 48 : height < 700 ? 75 : 106);
        ProfilesColumn.Width = new(compact ? 0 : width < 970 ? 184 : 207);
        Grid.SetRow(ProfilesPane, compact ? 0 : 1);
        Grid.SetColumnSpan(ProfilesPane, compact ? 2 : 1);
        ProfilesPane.Padding = new(compact ? 4 : 10);
        ProfilesPane.Margin = compact ? new(0, 0, 0, 6) : new(0, 0, 12, 0);
        ProfilesHeading.Visibility = ProfileListArea.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
        CompactProfileSelector.Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
        Grid.SetRow(ProfileActions, compact ? 0 : 1);
        Grid.SetColumn(ProfileActions, compact ? 1 : 0);
        Grid.SetColumnSpan(ProfileActions, compact ? 1 : 2);
        ProfileActions.Margin = compact ? new(0) : new(0, 0, 0, 8);
    }
    private ConnectionSettings ReadSettings()
    {
        if (!int.TryParse(PortBox.Text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out var port)) throw new RemoteException("INVALID_PORT", "Укажите SSH-порт числом.");
        var host = HostBox.Text.Trim();
        var pin = _savedSettings?.Host == host && _savedSettings.Port == port ? _savedSettings.Fingerprint : null;
        var user = UserBox.Text.Trim();
        var last = _savedSettings?.Host == host && _savedSettings.Port == port && _savedSettings.User == user ? _savedSettings.LastProfileId : null;
        return new(host, port, user, UseKeyBox.IsChecked == true, KeyPathBox.Text.Trim(), pin, ToolsBox.Text.Trim(), last);
    }
    private async Task UiAsync(Func<Task> action)
    {
        if (_busy) return;
        _busy = true; ProfilesList.IsEnabled = false; ConnectButton.IsEnabled = false; PrepareButton.IsEnabled = false; RunButton.IsEnabled = false; RollbackButton.IsEnabled = false;
        try { while (_polling) await Task.Delay(50, _closing.Token); await action(); }
        catch (OperationCanceledException) when (_closing.IsCancellationRequested) { }
        catch (ObjectDisposedException) when (_closing.IsCancellationRequested) { }
        catch (RemoteException error)
        {
            _model.Message = error.Code + ": " + error.Message;
            if (error.IsConnectivityFailure) Disconnect();
            if (_session is null) _sshDiagnostic = error.Code;
        }
        catch (ProtocolException error) { _model.Message = error.Code + ": Несовместимый ответ. Проверьте версию клиента и подготовьте сервер повторно."; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or FormatException) { _model.Message = "Не удалось прочитать файл или параметры. Проверьте выбранные пути и доступ."; }
        catch (Exception error) when (error is not (OutOfMemoryException or AccessViolationException))
        {
            ReportClientError(error);
        }
        finally
        {
            _busy = false; ProfilesList.IsEnabled = true; ConnectButton.IsEnabled = true;
            PrepareButton.IsEnabled = _session is not null; RunButton.IsEnabled = _control is not null && _selectedId is not null && _deployment?.Paused != true;
            RollbackButton.IsEnabled = _session is not null && _deployment?.Previous is not null;
        }
    }
    internal void ReportClientError(Exception error)
    {
        _model.Message = ClientErrorLog.Write("window-action", error)
            ? "Действие прервано из-за ошибки клиента. Журнал сохранён в %LOCALAPPDATA%\\ProjZ\\last-client-error.txt."
            : "Действие прервано из-за ошибки клиента. Не удалось сохранить журнал Windows-клиента.";
    }
    private async void Connect_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var settings = ReadSettings(); settings.Validate();
        var secret = SecretBox.Password;
        Disconnect();
        _model.Message = "Подключение к Ubuntu…";
        try { _session = await SshSession.ConnectAsync(settings, secret, _closing.Token); }
        catch (HostKeyException error) when (!error.Changed)
        {
            if (MessageBox.Show(this, "Сверьте отпечаток с администратором Ubuntu:\n\n" + error.Fingerprint + "\n\nДоверять этому ключу?", "Первое подключение", MessageBoxButton.YesNo, MessageBoxImage.Question) != MessageBoxResult.Yes) return;
            settings = settings with { Fingerprint = error.Fingerprint };
            _session = await SshSession.ConnectAsync(settings, secret, _closing.Token);
        }
        secret = ""; SecretBox.Clear(); _savedSettings = settings; _settingsStore.Save(settings);
        _selectedId = settings.LastProfileId;
        _control = new(_session); _model.ConnectionStatus = "Ubuntu подключена";
        _sshDiagnostic = "OK";
        _model.Message = "SSH подключён. Подготовьте сервер или обновите профили.";
        await DetectUbuntuSettingsAsync();
        await LoadProfilesAsync();
    });
    private void Disconnect()
    {
        _session?.Dispose(); _session = null; _control = null;
        _detectedPlatformVersion = null;
        _detectedUbuntuTimeZone = null;
        ApplySuggestedTimeZone();
        if (AutoPlatformBox.IsChecked == true) ShowDetectedPlatform();
        _model.ConnectionStatus = "Нет связи с Ubuntu"; SecretBox.Clear(); AdminSecretBox.Clear();
        ResetAccess();
        _sshDiagnostic = "DISCONNECTED";
        _doctor = null;
        _deployment = null;
        DeploymentText.Text = "";
        _model.ExecutionModeText = "Проверка Ubuntu и экспортёра ожидает подключения.";
    }
    private void Disconnect_Click(object sender, RoutedEventArgs e) { if (!_busy) Disconnect(); }
    private void ChooseKey_Click(object sender, RoutedEventArgs e)
    { var dialog = new OpenFileDialog { Title = "Выберите SSH-ключ" }; if (dialog.ShowDialog(this) == true) KeyPathBox.Text = dialog.FileName; }
    private void ChooseTools_Click(object sender, RoutedEventArgs e)
    { var dialog = new OpenFolderDialog { Title = "Папка OneScript и gitsync" }; if (dialog.ShowDialog(this) == true) ToolsBox.Text = dialog.FolderName; }
    private void ChooseOffline_Click(object sender, RoutedEventArgs e)
    {
        if (_busy) return;
        var dialog = new OpenFolderDialog { Title = "Офлайн-комплект для Ubuntu 24.04 amd64" };
        if (dialog.ShowDialog(this) == true) OfflineDirectoryBox.Text = dialog.FolderName;
    }
    private void ChoosePlatform_Click(object sender, RoutedEventArgs e)
    {
        if (_busy) return;
        var dialog = new OpenFileDialog { Title = "Пакеты платформы 1С для Ubuntu amd64", Filter = "Пакеты Debian (*.deb)|*.deb", Multiselect = true };
        if (dialog.ShowDialog(this) != true) return;
        _platformPackages = dialog.FileNames;
        PlatformPackagesText.Text = string.Join(Environment.NewLine, dialog.SafeFileNames);
        ClearPlatformButton.IsEnabled = true;
    }

    private void ClearPlatform_Click(object sender, RoutedEventArgs e)
    {
        if (_busy) return;
        _platformPackages = [];
        PlatformPackagesText.Text = "";
        ClearPlatformButton.IsEnabled = false;
    }
    private async void Prepare_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var session = _session ?? throw new RemoteException("NO_CONNECTION", "Сначала подключитесь к Ubuntu.");
        var settings = ReadSettings();
        if (_savedSettings is null || settings.Host != _savedSettings.Host || settings.Port != _savedSettings.Port || settings.User != _savedSettings.User)
            throw new RemoteException("RECONNECT_REQUIRED", "Параметры сервера изменены. Сначала подключитесь заново.");
        var packages = _platformPackages;
        var offline = OfflineDirectoryBox.Text.Trim();
        if (packages.Length > 0 && MessageBox.Show(this,
            "Ubuntu установит выбранные пакеты 1С с правами администратора. Используйте дистрибутив, полученный от вашей организации. Продолжить?",
            "Установка платформы 1С", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
        try
        {
            var result = await new ServerInstaller(session).PrepareAsync(settings, AdminSecretBox.Password, Path.Combine(AppContext.BaseDirectory, "server"),
                new Progress<string>(text => _model.Message = text), _closing.Token, packages, offline, InstallVirtualDisplayBox.IsChecked == true);
            _savedSettings = settings; _settingsStore.Save(settings);
            _platformPackages = [];
            PlatformPackagesText.Text = "";
            ClearPlatformButton.IsEnabled = false;
            _model.Message = string.IsNullOrEmpty(result.PlatformVersion) ? "Службы установлены. Профили и состояние сохранены."
                : $"Платформа 1С {result.PlatformVersion} установлена. Перед выгрузкой требуется проверить совместимость.";
            // A new SSH login picks up the operator group assigned by the installer.
            await session.ReconnectAsync(_closing.Token);
            await DetectUbuntuSettingsAsync();
            await LoadProfilesAsync();
        }
        finally { AdminSecretBox.Clear(); }
    });
    private async Task<T> SendAsync<TParameters, T>(ControlRequest<TParameters> request) where T : class
    {
        var control = _control ?? throw new RemoteException("NO_CONNECTION", "Сначала подключитесь к Ubuntu.");
        var response = await control.SendAsync<TParameters, T>(request, _closing.Token);
        if (response.Error?.Code == "UNKNOWN_OPERATION" && request.Operation is "profile-clone" or "profile-delete")
            throw new RemoteException("UPDATE_REQUIRED", "Откройте «Сервер» → «Подготовить сервер», чтобы обновить управление профилями.");
        if (response.Error?.Code == "UNKNOWN_OPERATION" && request.Operation.EndsWith("-sealed", StringComparison.Ordinal))
            throw new RemoteException("UPDATE_REQUIRED", "Чтобы сохранить доступ в зашифрованном виде, нажмите «Сервер» → «Подготовить сервер».");
        if (response.Error is not null) throw new RemoteException(response.Error.Code, response.Error.Message);
        return response.Result ?? throw new ProtocolException("INVALID_RESPONSE");
    }
    private async Task ReadDoctorAsync()
    {
        var doctor = await SendAsync<EmptyParameters, DoctorResult>(ControlRequests.Doctor());
        _doctor = doctor;
        const string gitPrefix = "git version ";
        var version = doctor.GitVersion.StartsWith(gitPrefix, StringComparison.Ordinal) ? doctor.GitVersion[gitPrefix.Length..] : doctor.GitVersion;
        var execution = doctor.ExecutorReady ? "Исполнитель доступен." : doctor.Capabilities.SourceTrial
            ? "Доступна пробная выгрузка. Рабочая отправка в GitLab пока заблокирована."
            : "Нажмите «Подготовить сервер», чтобы обновить службу и включить пробную выгрузку.";
        _model.ExecutionModeText = $"Ubuntu подключена. Git {version}, gitsync {doctor.GitsyncVersion}. {execution}";
    }

    private async Task LoadProfilesAsync()
    {
        await ReadDoctorAsync();
        if (_session is { } session)
        {
            _deployment = await new ServerInstaller(session).ReadDeploymentAsync(_closing.Token);
            DeploymentText.Text = _deployment?.Paused == true
                ? "Таймеры приостановлены после отката. Для возобновления подготовьте сервер."
                : _deployment?.Previous is null ? "" : "Доступна предыдущая версия службы.";
        }
        var listed = await SendAsync<EmptyParameters, ProfileListResult>(ControlRequests.ListProfiles());
        var selected = _selectedId;
        _loadingProfiles = true;
        try
        {
            _model.Profiles.Clear();
            foreach (var profile in listed.Profiles) _model.Profiles.Add(profile);
            ProfilesList.SelectedItem = _model.Profiles.FirstOrDefault(p => p.Profile.ProfileId == selected);
            if (ProfilesList.SelectedItem is null && _model.Profiles.Count > 0) ProfilesList.SelectedIndex = 0;
        }
        finally { _loadingProfiles = false; }
        LoadProfileFields();
        if (ProfilesList.SelectedItem is { } item) ProfilesList.ScrollIntoView(item);
        if (_selectedId is Guid id)
        {
            RememberProfile(id);
            await RefreshAccessAsync(id);
        }
        await RefreshSelectedAsync();
        _pollTimer.Start();
    }
    private async void Rollback_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        RequireConnectedServer();
        if (_session is not { } session || _deployment?.Previous is null) return;
        if (MessageBox.Show(this, "Вернуть предыдущие скрипты и настройки службы Ubuntu? Таймеры будут приостановлены. Профили и история сохранятся.",
            "Откат службы", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
        var installer = new ServerInstaller(session);
        try
        {
            var restored = await installer.RollbackAsync(_closing.Token);
            _model.Message = "Восстановлен предыдущий выпуск " + restored.Release + ". Таймеры приостановлены.";
        }
        finally
        {
            await LoadProfilesAsync();
        }
    });
    private async void Refresh_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        await DetectUbuntuSettingsAsync();
        await LoadProfilesAsync();
    });

    private async Task DetectUbuntuSettingsAsync()
    {
        if (_session is not { } session) return;
        _detectedPlatformVersion = await session.DetectLatestPlatformVersionAsync(_closing.Token);
        if (AutoPlatformBox.IsChecked == true) ShowDetectedPlatform();
        _detectedUbuntuTimeZone = await session.DetectUbuntuTimeZoneAsync(_closing.Token);
        ApplySuggestedTimeZone();
    }

    private void ApplySuggestedTimeZone()
    {
        if (_automaticTimeZone)
            SetTimeZone(SourceTimeZone.Suggest(SourceBox.Text, _savedSettings?.Host, _detectedUbuntuTimeZone));
    }

    private void SetTimeZone(string value)
    {
        _settingTimeZone = true;
        try { TimeZoneBox.Text = value; }
        finally { _settingTimeZone = false; }
    }

    private void SuggestTimeZone_Click(object sender, RoutedEventArgs e)
    {
        _automaticTimeZone = true;
        ApplySuggestedTimeZone();
    }

    private void ShowDetectedPlatform()
    {
        PlatformBox.Text = _detectedPlatformVersion ?? "";
        PlatformDetectionText.Text = _session is not null && _detectedPlatformVersion is null
            ? "На Ubuntu не найден исполняемый файл платформы 1С 8.3."
            : "";
    }

    private void AutoPlatform_Click(object sender, RoutedEventArgs e)
    {
        if (AutoPlatformBox.IsChecked == true) ShowDetectedPlatform();
        else PlatformDetectionText.Text = "";
    }

    private string ProfilePlatformVersion => AutoPlatformBox.IsChecked == true ? AutomaticPlatformVersion : PlatformBox.Text.Trim();

    private void LoadPlatformEditor(string savedVersion)
    {
        AutoPlatformBox.IsChecked = savedVersion == AutomaticPlatformVersion;
        if (AutoPlatformBox.IsChecked == true) ShowDetectedPlatform();
        else
        {
            PlatformBox.Text = savedVersion;
            PlatformDetectionText.Text = "";
        }
    }

    private void NewProfile_Click(object sender, RoutedEventArgs e)
    {
        if (_busy) return;
        ClearProfileEditor();
    }

    private void ClearProfileEditor()
    {
        ProfilesList.SelectedItem = null; _selectedId = null;
        ProfileNameBox.Clear(); SourceBox.Clear(); RemoteBox.Clear(); IdentityBox.Clear(); BranchBox.Text = "export-1c";
        ExtensionNameBox.Clear();
        BotEmailBox.Clear();
        LoadPlatformEditor(AutomaticPlatformVersion);
        _automaticTimeZone = true;
        ApplySuggestedTimeZone();
        ScheduleBox.IsChecked = false; IntervalBox.Text = "60"; IntervalUnitBox.SelectedIndex = 0;
        ResetHistory(); ResetAccess();
        WizardTabs.SelectedIndex = 1;
        _model.OperationText = "Профиль ещё не сохранён."; _model.JournalText = "";
    }
    private async void Profiles_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loadingProfiles) return;
        LoadProfileFields();
        if (_selectedId is Guid id && _control is not null)
            await UiAsync(async () => { RememberProfile(id); await RefreshAccessAsync(id); await RefreshSelectedAsync(); });
    }

    private void RememberProfile(Guid? id)
    {
        if (_savedSettings is null || _savedSettings.LastProfileId == id) return;
        _savedSettings = _savedSettings with { LastProfileId = id };
        _settingsStore.Save(_savedSettings);
    }

    private void LoadProfileFields()
    {
        if (ProfilesList.SelectedItem is not ProfileSnapshot snapshot)
        {
            _selectedId = null;
            ResetAccess();
            UpdateHistoryContinuation();
            ConfirmHistoryButton.IsEnabled = false;
            return;
        }
        if (_selectedId != snapshot.Profile.ProfileId) ResetAccess();
        if (_historyProfile != snapshot.Profile.ProfileId) ResetHistory();
        _selectedId = snapshot.Profile.ProfileId;
        _automaticTimeZone = false;
        ProfileNameBox.Text = snapshot.Profile.Name; SourceBox.Text = snapshot.Profile.Source.Endpoint;
        IdentityBox.Text = snapshot.Profile.Source.Identity;
        ExtensionNameBox.Text = snapshot.Profile.Source.ExtensionName ?? "";
        LoadPlatformEditor(snapshot.Profile.Source.PlatformVersion);
        RemoteBox.Text = snapshot.Profile.Target.Remote; BranchBox.Text = snapshot.Profile.Target.Branch;
        BotEmailBox.Text = snapshot.Profile.Target.BotEmail ?? "";
        SetTimeZone(snapshot.Profile.TimeZone); ScheduleBox.IsChecked = snapshot.Profile.Schedule.Enabled;
        IntervalBox.Text = snapshot.Profile.Schedule.Interval.ToString(CultureInfo.InvariantCulture);
        IntervalUnitBox.SelectedIndex = snapshot.Profile.Schedule.Unit == "hours" ? 1 : 0;
        UpdateHistoryContinuation();
        UpdateWizard();
    }
    private async void SaveProfile_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        RequireConnectedServer();
        var endpoint = SourceBox.Text.Trim();
        var identity = string.IsNullOrWhiteSpace(IdentityBox.Text) ? "source-" + Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(endpoint)))[..24] : IdentityBox.Text.Trim();
        var previous = (ProfilesList.SelectedItem as ProfileSnapshot)?.Profile;
        var extension = ExtensionNameBox.Text.Trim();
        if (extension.Length > 0 && !System.Text.RegularExpressions.Regex.IsMatch(extension, @"\A\p{L}[\p{L}\p{Nd}_]*\z"))
            throw new RemoteException("INVALID_EXTENSION", "Введите имя расширения из Конфигуратора. Оно начинается с буквы и может содержать буквы, цифры и подчёркивание.");
        var botEmail = BotEmailBox.Text.Trim();
        if (botEmail.Length > 0 && !System.Text.RegularExpressions.Regex.IsMatch(botEmail, @"\A[A-Za-z0-9.!#$%+_~-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\z"))
            throw new RemoteException("INVALID_BOT_EMAIL", "На вкладке GitLab введите email бота целиком или оставьте поле пустым.");
        var parameters = new SaveProfileParameters(_selectedId, ProfileNameBox.Text.Trim(), "server-main",
            new(endpoint, identity, ProfilePlatformVersion, previous?.Source.CredentialRef ?? "source-main", extension.Length == 0 ? null : extension),
            new(RemoteBox.Text.Trim(), BranchBox.Text.Trim(), previous?.Target.CredentialRef ?? "git-main", botEmail.Length == 0 ? null : botEmail), TimeZoneBox.Text.Trim());
        var saved = await SendAsync<SaveProfileParameters, ProfileSnapshot>(ControlRequests.SaveProfile(parameters));
        ClearAccessResults();
        _selectedId = saved.Profile.ProfileId; _model.Message = "Профиль сохранён."; await LoadProfilesAsync();
    });
    private async void Run_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var id = _selectedId ?? throw new RemoteException("PROFILE_REQUIRED", "Сохраните и выберите профиль.");
        EnsureHistoryChoice();
        if (!_pendingStarts.ContainsKey(id) && !await ConfirmFirstPublicationAsync(id)) return;
        if (!_pendingStarts.TryGetValue(id, out var request)) { request = ControlRequests.StartRun(id); _pendingStarts.Add(id, request); }
        var accepted = await SendAsync<ProfileParameters, RunStartResult>(request);
        _pendingStarts.Remove(id); _model.Message = "Сервер принял операцию " + accepted.OperationId + ". Окно можно закрыть.";
        await RefreshSelectedAsync();
    });
    private async void Schedule_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var id = RequireSavedProfile().ProfileId;
        if (ScheduleBox.IsChecked == true)
        {
            if (_deployment?.Paused == true)
                throw new RemoteException("DEPLOYMENT_PAUSED", "После отката сначала подготовьте сервер.");
            EnsureHistoryChoice();
            if (!await ConfirmFirstPublicationAsync(id)) return;
        }
        if (!int.TryParse(IntervalBox.Text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out var interval)) throw new RemoteException("INVALID_INTERVAL", "Введите положительный целый интервал.");
        await SendAsync<SetScheduleParameters, ProfileSnapshot>(ControlRequests.SetSchedule(new(id, ScheduleBox.IsChecked == true, interval, IntervalUnitBox.SelectedIndex == 1 ? "hours" : "minutes")));
        _model.Message = "Расписание сохранено. Текущая операция продолжит работу."; await LoadProfilesAsync();
    });

    private void ResetHistory()
    {
        _historyProfile = null;
        _savedHistoryPlan = null;
        _historyCheck = null;
        _pendingHistoryConfirmation = null;
        HistoryModeBox.SelectedIndex = 0;
        HistoryVersionBox.Clear();
        HistoryDirectoryBox.Text = "source";
        HistoryStatusText.Text = "";
        AuthorsFileBox.Clear();
        AuthorsImportPanel.Visibility = Visibility.Collapsed;
        ConfirmHistoryButton.IsEnabled = false;
    }

    private ProfileConfiguration RequireSavedProfile()
    {
        RequireConnectedServer();
        if (ProfilesList.SelectedItem is not ProfileSnapshot snapshot)
            throw new RemoteException("PROFILE_REQUIRED", "Заполните источник и GitLab, затем нажмите «Сохранить профиль».");
        var saved = snapshot.Profile;
        if (saved.Source.Endpoint != SourceBox.Text.Trim() ||
            (saved.Source.ExtensionName ?? "") != ExtensionNameBox.Text.Trim() ||
            saved.Source.Identity != IdentityBox.Text.Trim() || saved.Source.PlatformVersion != ProfilePlatformVersion ||
            saved.Target.Remote != RemoteBox.Text.Trim() || saved.Target.Branch != BranchBox.Text.Trim() ||
            (saved.Target.BotEmail ?? "") != BotEmailBox.Text.Trim() ||
            saved.TimeZone != TimeZoneBox.Text.Trim())
            throw new RemoteException("PROFILE_SAVE_REQUIRED", "Нажмите «Сохранить профиль», чтобы применить изменения.");
        return saved;
    }

    private async void CloneProfile_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var source = RequireSavedProfile();
        var dialog = new CloneProfileWindow(source, (values, requestId) =>
            SendAsync<CloneProfileParameters, ProfileSnapshot>(ControlRequests.CloneProfile(values, requestId)), _closing.Token) { Owner = this };
        if (dialog.ShowDialog() != true || dialog.Created is not { } created) return;
        ResetAccess();
        _selectedId = created.Profile.ProfileId;
        await LoadProfilesAsync();
        WizardTabs.SelectedIndex = 4;
        _model.Message = $"Создан профиль «{created.Profile.Name}». Ветка {created.Profile.Target.Branch} появится при первой отправке.";
    });

    private async void DeleteProfile_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        RequireConnectedServer();
        if (ProfilesList.SelectedItem is not ProfileSnapshot selected) return;
        var profile = selected.Profile;
        var prompt = $"Удалить профиль «{profile.Name}» с Ubuntu для всех операторов?\n\n" +
            $"Хранилище: {profile.Source.Endpoint}\nGitLab: {profile.Target.Remote}\nВетка: {profile.Target.Branch}\n\n" +
            "Будут удалены расписание, сохранённые доступы, журнал и локальная копия Git, включая неотправленные коммиты. " +
            "Хранилище 1С и опубликованная ветка сохранятся.";
        if (MessageBox.Show(this, prompt, "Удалить профиль", MessageBoxButton.YesNo, MessageBoxImage.Warning,
                MessageBoxResult.No) != MessageBoxResult.Yes) return;
        var removed = await SendAsync<ProfileParameters, ProfileParameters>(ControlRequests.DeleteProfile(profile.ProfileId));
        if (removed.ProfileId != profile.ProfileId) throw new ProtocolException("INVALID_RESPONSE");
        _pendingStarts.Remove(removed.ProfileId);
        ClearProfileEditor();
        RememberProfile(null);
        await LoadProfilesAsync();
        _model.Message = $"Профиль «{profile.Name}» удалён с Ubuntu.";
    });

    private HistoryParameters HistoryInput(ProfileConfiguration saved)
    {
        var mode = HistoryModeBox.SelectedIndex switch { 1 => "resume", 2 => "partial", 3 => "append", _ => "full" };
        long version = 0;
        var text = HistoryVersionBox.Text.Trim();
        if (mode != "full" && text.Length > 0 &&
            (!long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out version) || version is < 1 or > int.MaxValue))
            throw new RemoteException("INVALID_VERSION", "Введите положительный номер версии.");
        if (mode == "partial" && version < 2)
            throw new RemoteException("INVALID_VERSION", "Укажите версию от 2 для частичной выгрузки.");
        if (mode == "append" && version == 0)
            throw new RemoteException("INVALID_VERSION", "Введите первую версию, которую нужно добавить в ветку.");
        return new(saved.ProfileId, mode, version, HistoryDirectoryBox.Text.Trim());
    }

    private void EnsureHistoryChoice()
    {
        var saved = RequireSavedProfile();
        if (SelectedHistoryState() is { LastExportedVersion: > 0 }) return;
        var input = HistoryInput(saved);
        if (_savedHistoryPlan is { } plan && _historyProfile == input.ProfileId &&
            plan.Mode == input.Mode && plan.Directory == input.Directory &&
            (input.Mode == "full" || (input.Mode is "partial" or "append"
                ? input.Version == plan.FirstVersion : input.Version == 0 || input.Version == plan.BaselineVersion))) return;
        if (_savedHistoryPlan is null && input.Mode == "full" && input.Directory == "source") return;
        throw new RemoteException("HISTORY_CONFIRM_REQUIRED", "Проверьте и подтвердите начальную версию в настройках профиля.");
    }

    private async void InspectHistory_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var input = HistoryInput(RequireSavedProfile());
        _historyCheck = null;
        _pendingHistoryConfirmation = null;
        ConfirmHistoryButton.IsEnabled = false;
        HistoryStatusText.Text = "Ubuntu сверяет историю и выбранную ветку…";
        try
        {
            var response = await SendAsync<HistoryParameters, HistoryPlanResult>(ControlRequests.InspectHistory(input));
            if (response.ProfileId != input.ProfileId || response is not { Plan: { } plan, Proof: not null })
                throw new ProtocolException("INVALID_RESPONSE");
            if (_selectedId != input.ProfileId || SelectedHistoryState() is { LastExportedVersion: > 0 }) return;
            _historyCheck = (input, response);
            HistoryStatusText.Text = PlanDescription(plan);
            ConfirmHistoryButton.IsEnabled = true;
        }
        catch (RemoteException error) when (error.Code == "HISTORY_IMMUTABLE" && _selectedId == input.ProfileId)
        {
            // A worker can finish the first snapshot while this editor is open.
            HistoryStatusText.Text = "";
            await RefreshSelectedAsync();
            if (SelectedHistoryState() is not { LastExportedVersion: > 0 }) throw;
        }
        catch
        {
            HistoryStatusText.Text = "";
            throw;
        }
    });

    private async void ConfirmHistory_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        if (_historyCheck is not { } check || check.Input != HistoryInput(RequireSavedProfile()) || check.Result.Plan is not { } plan)
            throw new RemoteException("BASELINE_RECHECK", "Параметры изменились. Повторите проверку начальной версии.");
        var input = check.Input with
        {
            ExpectedSha = plan.BaselineSha,
            Version = plan.Mode == "resume" ? plan.BaselineVersion : check.Input.Version,
            Proof = check.Result.Proof
        };
        var request = _pendingHistoryConfirmation ??= ControlRequests.ConfirmHistory(input);
        var response = await SendAsync<HistoryParameters, HistoryPlanResult>(request);
        if (response.ProfileId != input.ProfileId || response.Plan is null)
            throw new ProtocolException("INVALID_RESPONSE");
        if (_selectedId != input.ProfileId) return;
        _pendingHistoryConfirmation = null;
        _historyCheck = null;
        ConfirmHistoryButton.IsEnabled = false;
        ShowSavedHistory(input.ProfileId, response.Plan);
        _model.Message = "Начальная версия сохранена.";
        await RefreshSelectedAsync();
    });

    private void ShowSavedHistory(Guid id, HistoryPlan? plan)
    {
        ResetHistory();
        _historyProfile = id;
        _savedHistoryPlan = plan;
        if (plan is null) return;
        HistoryModeBox.SelectedIndex = plan.Mode switch { "resume" => 1, "partial" => 2, "append" => 3, _ => 0 };
        HistoryVersionBox.Text = plan.Mode switch
        {
            "resume" => plan.BaselineVersion.ToString(CultureInfo.InvariantCulture),
            "partial" or "append" => plan.FirstVersion.ToString(CultureInfo.InvariantCulture),
            _ => ""
        };
        HistoryDirectoryBox.Text = plan.Directory;
        HistoryStatusText.Text = PlanDescription(plan);
    }

    private ProfileState? SelectedHistoryState()
    {
        var selected = ProfilesList.SelectedItem as ProfileSnapshot;
        if (selected is not null && _runDiagnostic is { } status && status.ProfileId == selected.Profile.ProfileId &&
            status.State.LastExportedVersion >= selected.State.LastExportedVersion &&
            status.State.LastPublishedVersion >= selected.State.LastPublishedVersion)
            return status.State;
        return selected?.State;
    }

    private void UpdateHistoryContinuation()
    {
        var description = WorkspaceViewModel.HistoryContinuation(SelectedHistoryState());
        if (description is null && _historyProfile == _selectedId && _savedHistoryPlan is { Mode: "append" } append)
            description = $"Начальная версия сохранена. Следующая выгрузка добавит версию {append.FirstVersion} в выбранную ветку.";
        HistoryExpander.Header = description is null ? "С какой версии начать" : "Продолжение выгрузки";
        HistorySetupPanel.Visibility = description is null ? Visibility.Visible : Visibility.Collapsed;
        HistoryContinuationText.Visibility = description is null ? Visibility.Collapsed : Visibility.Visible;
        HistoryContinuationText.Text = description ?? "";
        if (description is not null)
        {
            _historyCheck = null;
            _pendingHistoryConfirmation = null;
            ConfirmHistoryButton.IsEnabled = false;
        }
    }

    private static string PlanDescription(HistoryPlan plan) => plan.Mode switch
    {
        "resume" => $"В Git подтверждена версия {plan.BaselineVersion} ({plan.BaselineSha}). Продолжить с {plan.FirstVersion}. Проверена вершина ветки.",
        "append" => $"Первая версия для выгрузки — {plan.FirstVersion}. Новый коммит продолжит ветку с {plan.BaselineSha?[..8]}. Файлы в «{plan.Directory}» будут приведены к снимку выбранной версии. Предыдущие версии 1С не сверяются.",
        "partial" => $"Перенос начнётся с версии {plan.FirstVersion}. Более ранние версии останутся за пределами новой ветки.",
        _ => "Перенос начнётся с первой версии."
    };

    private void ImportAuthors_Click(object sender, RoutedEventArgs e)
    {
        AuthorsImportPanel.Visibility = Visibility.Visible;
        AuthorsFileBox.Focus();
    }

    private async void SaveAuthors_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var id = _selectedId ?? throw new RemoteException("PROFILE_REQUIRED", "Сохраните и выберите профиль.");
        var authors = await AuthorTable.ReadAsync(AuthorsFileBox.Text, _closing.Token);
        await SendAsync<HistoryAuthorsParameters, ProfileSnapshot>(ControlRequests.SaveAuthors(new(id, authors)));
        AuthorsFileBox.Clear();
        AuthorsImportPanel.Visibility = Visibility.Collapsed;
        _model.Message = "Таблица авторов сохранена для новых коммитов.";
    });

    private async Task RefreshSelectedAsync()
    {
        if (_selectedId is not Guid id) return;
        if (_historyProfile != id)
        {
            try
            {
                var history = await SendAsync<ProfileParameters, HistoryPlanResult>(ControlRequests.ReadHistory(id));
                if (_selectedId != id) return;
                ShowSavedHistory(id, history.Plan);
            }
            catch (RemoteException error) when (error.Code == "UNKNOWN_OPERATION")
            {
                if (_selectedId == id) ShowSavedHistory(id, null);
            }
        }
        var status = await SendAsync<RunStatusParameters, RunStatusResult>(ControlRequests.RunStatus(id));
        if (_selectedId != id) return;
        _runDiagnostic = status;
        UpdateHistoryContinuation();
        _model.OperationText = status.Operation is null
            ? $"Операций пока нет.\nВыгружено: {status.State.LastExportedVersion}; опубликовано: {status.State.LastPublishedVersion}" :
            $"Последняя выгрузка{RunTime(status.Operation)} · {status.Operation.OperationId}\n{OperationLabel(status.Operation)}\n{status.Operation.Message}\nВыгружено: {status.State.LastExportedVersion}; опубликовано: {status.State.LastPublishedVersion}";
        _model.NextRunText = status.NextRunAt is null ? "Ближайший запуск: расписание выключено или ожидает завершения операции." : "Ближайший запуск: " + status.NextRunAt.Value.ToLocalTime().ToString("g", CultureInfo.CurrentCulture);
        var zone = ProfilesList.SelectedItem is ProfileSnapshot selected &&
            TimeZoneInfo.TryFindSystemTimeZoneById(selected.Profile.TimeZone, out var profileZone)
            ? profileZone : TimeZoneInfo.Utc;
        var journalDay = DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(DateTimeOffset.UtcNow, zone).Date);
        if (_journalProfile != id || _journalDay != journalDay)
        {
            _journalProfile = id;
            _journalDay = journalDay;
            _journalCursor = 0;
            _journalEntries.Clear();
        }
        for (var page = 0; page < 10; page++)
        {
            var log = await SendAsync<RunLogParameters, RunLogResult>(ControlRequests.RunLog(id, _journalCursor, 100));
            if (_selectedId != id) return;
            if (log.Truncated) _journalEntries.Clear();
            foreach (var entry in log.Entries) { _journalEntries.Enqueue(entry); while (_journalEntries.Count > 200) _journalEntries.Dequeue(); }
            _journalCursor = log.NextCursor;
            if (!log.HasMore) break;
        }
        _model.JournalText = string.Join(Environment.NewLine, _journalEntries.Select(entry => entry.Time.ToLocalTime().ToString("G", CultureInfo.CurrentCulture) + "  " + entry.Message));
        _model.ConnectionStatus = "Ubuntu подключена";
    }
    private async Task PollAsync()
    {
        if (_polling || _busy || _control is null || _selectedId is null) return;
        var session = _session;
        _polling = true;
        try { await RefreshSelectedAsync(); }
        catch (OperationCanceledException) when (_closing.IsCancellationRequested) { }
        catch (ObjectDisposedException) when (_closing.IsCancellationRequested || !ReferenceEquals(session, _session)) { }
        catch (RemoteException) when (!ReferenceEquals(session, _session)) { }
        catch (RemoteException error) when (error.IsConnectivityFailure) { _model.ConnectionStatus = "Нет связи; показано последнее известное состояние"; }
        catch (RemoteException error) { _model.Message = error.Code + ": " + error.Message; }
        catch (ProtocolException) { _model.Message = "Ответ сервера несовместим. Обновите клиент и сервер."; }
        catch (Exception error)
        {
            ClientErrorLog.Write("status-refresh", error);
            _pollTimer.Stop();
            _model.ConnectionStatus = "Статус Ubuntu не обновлён";
            _model.Message = "Автообновление приостановлено из-за ошибки клиента. Нажмите «Обновить», чтобы повторить.";
        }
        finally { _polling = false; }
    }
    private static string RunTime(RunOperation operation) => (operation.FinishedAt ?? operation.StartedAt) is { } at
        ? " · " + at.ToLocalTime().ToString("g", CultureInfo.CurrentCulture) : "";

    private static string OperationLabel(RunOperation operation) => operation.Stage switch
    {
        "waitingForSource" => "Ожидает освобождения хранилища",
        "queued" => "Принято сервером, ожидает запуска",
        "checking" => "Выполняется на Ubuntu",
        "completed" => "Операция завершена",
        "published" => "Отправка в Git подтверждена",
        "noChanges" => "Новых версий нет",
        "awaitingPublication" => "Ожидает отправки в Git",
        "failed" => "Операция завершилась ошибкой: " + operation.ErrorCode,
        "interrupted" => "Операция прервана; сервер восстановит запуск",
        _ => operation.Status
    };
}
