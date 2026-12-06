using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;
using ProjZ.Client.Connections;
using ProjZ.Client.Protocol;

namespace ProjZ.Client;

public partial class MainWindow
{
    private string? _caPath;
    private string _sshDiagnostic = "DISCONNECTED";
    private DoctorResult? _doctor;
    private AccessProbe? _sourceProbe;
    private AccessProbe? _gitProbe;
    private RunStatusResult? _runDiagnostic;
    private SourceTrialResult? _trialDiagnostic;
    private string? _trialCode;
    private PlatformStartDiagnostic? _sourceStart, _trialStart;

    private void UpdateWizard()
    {
        if (WizardTabs is null || ReviewText is null) return;
        PreviousButton.IsEnabled = WizardTabs.SelectedIndex > 0;
        NextButton.IsEnabled = WizardTabs.SelectedIndex < WizardTabs.Items.Count - 1;
        SaveProfileButton.Visibility = WizardTabs.SelectedIndex > 0 ? Visibility.Visible : Visibility.Collapsed;
        ReviewText.Text = string.IsNullOrWhiteSpace(ProfileNameBox.Text)
            ? "Выберите или сохраните профиль."
            : $"{ProfileNameBox.Text.Trim()}\n{SourceBox.Text.Trim()} → {RemoteBox.Text.Trim()}\nВетка: {BranchBox.Text.Trim()}";
    }

    private void WizardTabs_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (ReferenceEquals(e.Source, WizardTabs)) UpdateWizard();
    }

    private void PreviousStep_Click(object sender, RoutedEventArgs e) => WizardTabs.SelectedIndex--;
    private void NextStep_Click(object sender, RoutedEventArgs e) => WizardTabs.SelectedIndex++;

    private void Remote_Changed(object sender, TextChangedEventArgs e)
    {
        if (GitSshPanel is null || GitHttpsPanel is null) return;
        var ssh = RemoteBox.Text.Trim().StartsWith("ssh://", StringComparison.Ordinal);
        GitSshPanel.Visibility = ssh ? Visibility.Visible : Visibility.Collapsed;
        GitHttpsPanel.Visibility = ssh ? Visibility.Collapsed : Visibility.Visible;
    }

    private void RequireConnectedServer()
    {
        if (_control is null || _savedSettings is null)
            throw new RemoteException("NO_CONNECTION", "Сначала подключитесь к Ubuntu на вкладке «Сервер».");
        var shown = ReadSettings();
        if (shown.Host != _savedSettings.Host || shown.Port != _savedSettings.Port || shown.User != _savedSettings.User)
            throw new RemoteException("RECONNECT_REQUIRED", "Адрес или пользователь Ubuntu изменились. Подключитесь заново.");
    }

    private void ClearAccessResults()
    {
        SourceReviewText.Text = GitReviewText.Text = "";
        _sourceProbe = _gitProbe = null;
        _sourceStart = _trialStart = null;
        _trialCode = null;
        _trialDiagnostic = null;
        TrialResultText.Text = "";
    }

    private void ResetAccess()
    {
        SourceUserBox.Clear();
        SourcePasswordBox.Clear();
        SessionPasswordBox.Clear();
        SessionDatabaseBox.Clear();
        SessionUserBox.Clear();
        SessionDatabasePanel.IsExpanded = false;
        ClearSessionDatabaseButton.IsEnabled = false;
        SessionDatabaseStatus.Text = "";
        GitUserBox.Clear();
        GitTokenBox.Clear();
        GitFingerprintBox.Clear();
        GitPublicKeyBox.Clear();
        SourceAccessText.Text = GitAccessText.Text = GitCaText.Text = "";
        _caPath = null;
        ClearGitCaBox.IsChecked = false;
        _runDiagnostic = null;
        ClearAccessResults();
    }

    private async Task RefreshAccessAsync(Guid id)
    {
        try { ShowAccess(id, await SendAsync<ProfileParameters, AccessStatus>(ControlRequests.ReadAccess(id))); }
        catch (RemoteException e) when (e.Code == "UNKNOWN_OPERATION")
        {
            SourceAccessText.Text = GitAccessText.Text = "На вкладке «Сервер» нажмите «Подготовить сервер», чтобы обновить управляющий скрипт.";
        }
        if (_selectedId != id) return;
        try
        {
            var database = await SendAsync<ProfileParameters, SessionDatabaseSettings>(ControlRequests.ReadSessionDatabase(id));
            ShowSessionDatabase(id, database);
        }
        catch (RemoteException e) when (e.Code == "UNKNOWN_OPERATION")
        {
            SessionDatabaseStatus.Text = "Чтобы использовать серверную базу, обновите службу кнопкой «Подготовить сервер».";
        }
    }

    private void ShowSessionDatabase(Guid id, SessionDatabaseSettings settings)
    {
        if (settings.ProfileId != id) throw new ProtocolException("INVALID_RESPONSE");
        if (_selectedId != id) return;
        SessionDatabaseBox.Text = settings.Address;
        SessionUserBox.Text = settings.Username;
        ClearSessionDatabaseButton.IsEnabled = settings.Address.Length > 0;
        SessionDatabasePanel.IsExpanded = settings.Address.Length > 0;
        SessionDatabaseStatus.Text = settings.Address.Length > 0 ? "Подключение к базе сохранено на Ubuntu." : "";
    }

    private async void SaveSessionDatabase_Click(object sender, RoutedEventArgs e) =>
        await UiAsync(() => SaveSessionDatabaseAsync(clear: false));

    private async void ClearSessionDatabase_Click(object sender, RoutedEventArgs e) =>
        await UiAsync(() => SaveSessionDatabaseAsync(clear: true));

    private async Task SaveSessionDatabaseAsync(bool clear)
    {
        var profile = RequireSavedProfile();
        var address = clear ? "" : SessionDatabaseBox.Text.Trim();
        if (!clear && !System.Text.RegularExpressions.Regex.IsMatch(address, @"\A[A-Za-z0-9][A-Za-z0-9.-]*(?::[0-9]{1,5})?\\[\p{L}\p{N}._-]+\z"))
            throw new RemoteException("INVALID_REQUEST", @"Введите сервер и имя базы через обратную косую черту, например srv1c\test.");
        try
        {
            var request = ControlRequests.SaveSessionDatabase(new(profile.ProfileId, profile.Source.Endpoint, address,
                clear ? "" : SessionUserBox.Text.Trim(), clear ? "" : SessionPasswordBox.Password));
            ShowSessionDatabase(profile.ProfileId, await SendAsync<SessionDatabaseParameters, SessionDatabaseSettings>(request));
            ClearAccessResults();
            _model.Message = clear ? "Снова выбран файловый режим." : "Подключение к базе сохранено. Нажмите «Проверить доступ к 1С».";
        }
        catch (RemoteException e) when (e.Code == "UNKNOWN_OPERATION")
        {
            throw new RemoteException("UPDATE_REQUIRED", "На вкладке «Сервер» нажмите «Подготовить сервер» для установки этой версии службы.");
        }
        finally { SessionPasswordBox.Clear(); }
    }

    private void ShowAccess(Guid id, AccessStatus status)
    {
        if (status.ProfileId != id) throw new ProtocolException("INVALID_RESPONSE");
        if (_selectedId != id) return;
        SourceAccessText.Text = status.SourceSaved ? "Доступ к 1С сохранён на Ubuntu." : "Доступ к 1С ещё не сохранён.";
        GitAccessText.Text = status.GitSaved ? "Доступ к GitLab сохранён на Ubuntu." : "Доступ к GitLab ещё не сохранён.";
        GitPublicKeyBox.Text = status.PublicKey ?? "";
        if (status.Fingerprint is not null && string.IsNullOrWhiteSpace(GitFingerprintBox.Text))
            GitFingerprintBox.Text = status.Fingerprint;
        if (_caPath is null)
            GitCaText.Text = status.CustomCa ? "Корпоративный CA сохранён на Ubuntu." : "Используются доверенные сертификаты Ubuntu.";
    }

    private async void SaveSourceAccess_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var profile = RequireSavedProfile();
        var username = SourceUserBox.Text.Trim();
        if (username.Length == 0)
            throw new RemoteException("SOURCE_USER_REQUIRED", "Введите имя пользователя хранилища 1С.");
        SourceReviewText.Text = "";
        _trialCode = null; _trialDiagnostic = null; _trialStart = null; TrialResultText.Text = "";
        _sourceProbe = null;
        _sourceStart = null;
        try
        {
            var request = ControlRequests.SaveSourceAccess(new(profile.ProfileId, profile.Source.Endpoint, username, SourcePasswordBox.Password));
            ShowAccess(profile.ProfileId, await SendAsync<SourceAccessParameters, AccessStatus>(request));
            _model.Message = "Доступ к хранилищу сохранён на Ubuntu. Проверьте подключение.";
        }
        finally { SourcePasswordBox.Clear(); }
    });

    private void ChooseCa_Click(object sender, RoutedEventArgs e)
    {
        if (_busy) return;
        var dialog = new OpenFileDialog { Title = "Корпоративный сертификат CA в формате PEM", Filter = "Сертификаты PEM (*.pem;*.crt)|*.pem;*.crt|Все файлы|*.*" };
        if (dialog.ShowDialog(this) != true) return;
        _caPath = dialog.FileName;
        ClearGitCaBox.IsChecked = false;
        GitCaText.Text = "Выбран CA: " + dialog.SafeFileName;
    }

    private async void SaveGitAccess_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var profile = RequireSavedProfile();
        var remote = profile.Target.Remote;
        var gitSsh = remote.StartsWith("ssh://", StringComparison.Ordinal);
        var username = gitSsh ? "" : GitUserBox.Text.Trim();
        var clearCa = !gitSsh && ClearGitCaBox.IsChecked == true;
        string? pem = null;
        if (!gitSsh && !clearCa && _caPath is { } path)
        {
            await using var stream = File.OpenRead(path);
            if (stream.Length is <= 0 or > 16_384)
                throw new RemoteException("GIT_CA_INVALID", "Выберите PEM-файл размером до 16 КБ.");
            using var reader = new StreamReader(stream);
            pem = await reader.ReadToEndAsync(_closing.Token);
        }
        try
        {
            var token = gitSsh ? "" : GitTokenBox.Password;
            if ((username.Length == 0) != (token.Length == 0))
                throw new RemoteException("GIT_ACCESS_REQUIRED", "Для смены доступа укажите и пользователя HTTPS, и токен.");
            var fingerprint = gitSsh ? GitFingerprintBox.Text.Trim() : null;
            if (gitSsh && (fingerprint?.Length != 50 || !fingerprint.StartsWith("SHA256:", StringComparison.Ordinal)))
                throw new RemoteException("GIT_PIN_REQUIRED", "Введите проверенный отпечаток SSH-ключа GitLab в формате SHA256.");
            GitReviewText.Text = "";
            _gitProbe = null;
            var request = ControlRequests.SaveGitAccess(new(profile.ProfileId, remote,
                username.Length == 0 ? null : username, token.Length == 0 ? null : token, pem, clearCa, fingerprint));
            var status = await SendAsync<GitAccessParameters, AccessStatus>(request);
            _caPath = null;
            ClearGitCaBox.IsChecked = false;
            ShowAccess(profile.ProfileId, status);
            _model.Message = "Доступ к GitLab сохранён на Ubuntu. Проверьте подключение.";
        }
        finally { GitTokenBox.Clear(); }
    });

    private async void GenerateGitKey_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var profile = RequireSavedProfile();
        var request = ControlRequests.GenerateGitKey(new(profile.ProfileId, profile.Target.Remote));
        ShowAccess(profile.ProfileId, await SendAsync<GitKeyParameters, AccessStatus>(request));
        _model.Message = "Открытый ключ готов. Добавьте его в GitLab и сохраните отпечаток сервера.";
    });

    private async void CheckSourceAccess_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
        await CheckAccessAsync(RequireSavedProfile(), "source"));

    private async void CheckGitAccess_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
        await CheckAccessAsync(RequireSavedProfile(), "git"));

    private async void CheckBothAccess_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var profile = RequireSavedProfile();
        await ReadDoctorAsync();
        await CheckAccessAsync(profile, "git");
        await CheckAccessAsync(profile, "source");
    });

    private async void TrialExport_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var profile = RequireSavedProfile();
        var input = TrialVersionBox.Text.Trim();
        var version = 0;
        if (input.Length > 0 && (!int.TryParse(input, System.Globalization.NumberStyles.None,
                System.Globalization.CultureInfo.InvariantCulture, out version) || version < 1))
            throw new RemoteException("INVALID_VERSION", "Укажите положительный номер версии или оставьте поле пустым.");
        _trialDiagnostic = null; _trialCode = null; _trialStart = null;
        TrialResultText.Text = "Ubuntu выгружает версию во временный каталог…";
        try
        {
            var result = await SendAsync<SourceTrialParameters, SourceTrialResult>(ControlRequests.TrialSource(profile.ProfileId, version));
            if (result.ProfileId != profile.ProfileId || (version != 0 && version != result.Version))
                throw new ProtocolException("INVALID_RESPONSE");
            _trialDiagnostic = result;
            _trialCode = "OK";
            var exportedVersion = result.Version == 0 ? "последней версии" : $"версии {result.Version}";
            TrialResultText.Text = $"Пробная выгрузка {exportedVersion} завершена. Файлов: {result.Files}, байт: {result.Bytes}.";
        }
        catch (RemoteException error)
        {
            _trialCode = error.Code;
            _trialStart = PlatformStartDiagnostic.FromMessage(error.Message);
            TrialResultText.Text = "Пробная выгрузка не завершена. " + error.Message;
            throw;
        }
        catch
        {
            _trialCode = "CHECK_FAILED";
            TrialResultText.Text = "Пробная выгрузка не завершена.";
            throw;
        }
    });

    private async Task CheckAccessAsync(ProfileConfiguration profile, string kind)
    {
        var source = kind == "source";
        var section = source ? "1С: " : "GitLab: ";
        var review = source ? SourceReviewText : GitReviewText;
        var step = source ? SourceAccessText : GitAccessText;
        try
        {
            _model.Message = "Ubuntu проверяет " + (source ? "хранилище 1С…" : "чтение репозитория GitLab…");
            step.Text = review.Text = section + "проверка выполняется…";
            if (source) { _sourceProbe = null; _sourceStart = null; } else _gitProbe = null;
            var probe = await SendAsync<AccessCheckParameters, AccessProbe>(ControlRequests.CheckAccess(profile.ProfileId, kind));
            if (probe.ProfileId != profile.ProfileId || probe.Kind != kind) throw new ProtocolException("INVALID_RESPONSE");
            if (source) _sourceProbe = probe; else _gitProbe = probe;
            step.Text = review.Text = section + DescribeAccess(probe);
            _model.Message = "Проверка завершена. Результат показан в мастере.";
        }
        catch (RemoteException error) when (!error.IsConnectivityFailure)
        {
            var diagnostic = new AccessProbe(profile.ProfileId, kind, error.Code, null, null, "notVerified");
            if (source)
            {
                _sourceProbe = diagnostic;
                _sourceStart = PlatformStartDiagnostic.FromMessage(error.Message);
            }
            else _gitProbe = diagnostic;
            step.Text = review.Text = section + error.Message;
            _model.Message = "Проверка завершилась ошибкой. Причина показана в мастере.";
        }
        catch
        {
            step.Text = review.Text = section + "проверка не завершилась.";
            throw;
        }
    }

    private static string DescribeAccess(AccessProbe probe) => probe.Code switch
    {
        "OK" when probe.Kind == "source" && probe.LatestVersion is null => "чтение истории проверено в пакетном режиме. Номер версии отчётом не подтверждён.",
        "OK" when probe.Kind == "source" => probe.LatestVersion > 0
            ? $"история доступна. Последняя версия: {probe.LatestVersion}." : "хранилище доступно, история пуста.",
        "OK" => (probe.BranchExists == true ? "репозиторий доступен, ветка существует. " : "репозиторий доступен, ветки пока нет. ")
            + (probe.WriteAccess == "denied" ? "Сервер отклонил доступ к записи." : "Запись в ветку не проверялась."),
        "SOURCE_ACCESS_REQUIRED" => "сначала сохраните учётные данные хранилища.",
        "SOURCE_RUNTIME_NOT_READY" or "EXECUTOR_NOT_READY" => "платформа 1С на Ubuntu ещё не проверена. Доступ к хранилищу пока не подтверждён.",
        "SOURCE_PLATFORM" => "проверьте версию платформы в профиле и на Ubuntu.",
        "SOURCE_PLATFORM_START" => "1С не смогла создать временную базу на Ubuntu.",
        "SOURCE_LICENSE" => "сеанс службы Ubuntu не получил лицензию 1С.",
        "SOURCE_DISPLAY_REQUIRED" => "на вкладке «Сервер» раскройте «Дистрибутив платформы 1С», включите Xvfb и нажмите «Подготовить сервер».",
        "SOURCE_LIBRARY_REQUIRED" => "на Ubuntu не хватает системной библиотеки платформы 1С.",
        "SOURCE_PLATFORM_TIMEOUT" => "платформа не завершила проверку за отведённое время.",
        "SOURCE_ARGUMENT_FORMAT" => "реквизиты содержат символы, которые проба не может безопасно передать платформе.",
        "SOURCE_AUTH" => "1С отклонила вход. Проверьте сохранённого пользователя хранилища. Если выбрана серверная база, проверьте также вход в неё.",
        "SOURCE_DATABASE_AUTH" => "серверная база 1С отклонила вход. На вкладке «Хранилище 1С» откройте «Лицензию выдаёт сервер 1С» и проверьте пользователя базы.",
        "SOURCE_DATABASE_UNAVAILABLE" => "с Ubuntu не удалось открыть TCP-соединение с кластером 1С. Проверьте имя сервера и порт в разделе «Лицензию выдаёт сервер 1С».",
        "SOURCE_REPORT_FAILED" => "Конфигуратор не сформировал отчёт об истории хранилища. Причина пока неизвестна.",
        "SOURCE_EXTENSION_REQUIRED" => "это хранилище расширения. На вкладке «Хранилище 1С» укажите имя расширения и сохраните профиль.",
        "SOURCE_EXTENSION_MISSING" => "Конфигуратор не открыл расширение. Для серверного сеанса подойдёт имя имеющегося в этой базе расширения без привязки к хранилищу.",
        "SOURCE_DATABASE_MISSING" => "кластер не нашёл указанную базу. Сверьте сервер и имя базы в разделе «Лицензию выдаёт сервер 1С» с окном запуска 1С.",
        "SOURCE_PLATFORM_MISMATCH" => "версии клиента и сервера 1С различаются. В параметрах источника выберите версию платформы кластера.",
        "SOURCE_REPOSITORY_UNAVAILABLE" => "с Ubuntu не удалось подключиться к хранилищу 1С. Проверьте адрес хранилища и его доступность с сервера.",
        "SOURCE_ID_CHANGED" => "история не совпадает с ранее привязанным хранилищем.",
        "SOURCE_HISTORY" => "не удалось прочитать историю хранилища. Проверьте адрес и доступ с Ubuntu.",
        "GIT_ACCESS_REQUIRED" => "сначала сохраните токен либо ключ и отпечаток SSH-сервера.",
        "GIT_AUTH" => "репозиторий отклонил учётные данные. Проверьте права, срок токена или регистрацию открытого ключа.",
        "GIT_TRUST" => "не удалось подтвердить сертификат или SSH-ключ GitLab.",
        "GIT_UNAVAILABLE" => "сервер недоступен с Ubuntu.",
        _ => "проверка завершилась ошибкой (" + probe.Code + ")."
    };

    private static string DiagnosticsDirectory => Path.Combine(ClientErrorLog.SettingsDirectory, "diagnostics");

    private async void SaveDiagnostics_Click(object sender, RoutedEventArgs e) => await UiAsync(async () =>
    {
        var report = DiagnosticReport.Create(_sshDiagnostic, _doctor, _sourceProbe, _gitProbe, _runDiagnostic,
            _trialCode, _trialDiagnostic, _sourceStart, _trialStart);
        var name = await DiagnosticReport.SaveAsync(DiagnosticsDirectory, report, _closing.Token);
        _model.Message = $"Диагностика сохранена. Нажмите «Открыть папку отчётов». Файл {name}.";
    });

    private async void OpenDiagnosticsFolder_Click(object sender, RoutedEventArgs e) => await UiAsync(() =>
    {
        if (!Directory.Exists(DiagnosticsDirectory))
            throw new RemoteException("DIAGNOSTICS_EMPTY", "Сначала нажмите «Сохранить диагностику».");
        var explorer = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"));
        explorer.ArgumentList.Add(DiagnosticsDirectory);
        using var process = Process.Start(explorer);
        return Task.CompletedTask;
    });

    private async Task<bool> ConfirmFirstPublicationAsync(Guid id)
    {
        var status = await SendAsync<RunStatusParameters, RunStatusResult>(ControlRequests.RunStatus(id));
        if (status.ProfileId != id) throw new ProtocolException("INVALID_RESPONSE");
        if (status.State.LastPublishedVersion > (_savedHistoryPlan?.BaselineVersion ?? 0) ||
            status.Operation?.Status is "queued" or "running") return true;
        UpdateWizard();
        var mode = _savedHistoryPlan is { } plan ? PlanDescription(plan) : "Перенос начнётся с первой версии.";
        return MessageBox.Show(this, ReviewText.Text + "\n\n" + mode + "\n\nПри выгрузке Ubuntu отправит историю в указанную ветку. Продолжить?",
            "Первая выгрузка", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes;
    }
}
