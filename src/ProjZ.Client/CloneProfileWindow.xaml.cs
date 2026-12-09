using System.Text.RegularExpressions;
using System.Windows;
using ProjZ.Client.Connections;
using ProjZ.Client.Protocol;

namespace ProjZ.Client;

public partial class CloneProfileWindow : Window
{
    private readonly ProfileConfiguration _source;
    private readonly Func<CloneProfileParameters, Guid, Task<ProfileSnapshot>> _create;
    private readonly CancellationToken _token;
    private readonly string _prefix;
    private Guid _requestId = Guid.NewGuid();
    private Dictionary<string, GitAuthor> _authors = [];
    internal ProfileSnapshot? Created { get; private set; }

    internal CloneProfileWindow(ProfileConfiguration source, Func<CloneProfileParameters, Guid, Task<ProfileSnapshot>> create, CancellationToken token)
    {
        _source = source;
        _create = create;
        _token = token;
        var endpoint = source.Source.Endpoint.TrimEnd('/');
        _prefix = endpoint[..(endpoint.LastIndexOf('/') + 1)];
        InitializeComponent();
        HttpsCredentials.Visibility = source.Target.Remote.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
            ? Visibility.Visible : Visibility.Collapsed;
        Height = Math.Min(Height, SystemParameters.WorkArea.Height - 24);
        Width = Math.Min(Width, SystemParameters.WorkArea.Width - 24);
        TemplateInfo.Text = $"Из профиля «{source.Name}» будут перенесены настройки GitLab, платформы, базы и расписания. " +
            (source.Schedule.Enabled ? $"Расписание включено, интервал — {source.Schedule.Interval} {(source.Schedule.Unit == "hours" ? "ч" : "мин")}." : "Расписание выключено.");
        EndpointPreview.Text = _prefix + "…";
        Loaded += (_, _) => ProfileName.Focus();
        Closing += (_, args) => args.Cancel = !IsEnabled;
    }

    private void StorageChanged(object sender, RoutedEventArgs args) =>
        EndpointPreview.Text = _prefix + StorageName.Text.Trim();

    private async void ImportAuthors_Click(object sender, RoutedEventArgs args)
    {
        IsEnabled = false;
        try { await ImportAuthorsAsync(); }
        finally { IsEnabled = true; }
    }

    private async Task<bool> ImportAuthorsAsync()
    {
        try
        {
            _authors = await AuthorTable.ReadAsync(AuthorsFileBox.Text, _token);
            AuthorCount.Text = $"Авторов в таблице: {_authors.Count}";
            AuthorsFileBox.Clear();
            Status.Text = "";
            return true;
        }
        catch (RemoteException error) { Status.Text = error.Message; }
        catch (OperationCanceledException) when (_token.IsCancellationRequested) { }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        {
            Status.Text = "Не удалось открыть файл авторов. Проверьте путь и права на чтение.";
        }
        return false;
    }

    private async void Create_Click(object sender, RoutedEventArgs args)
    {
        var storage = StorageName.Text.Trim();
        if (string.IsNullOrWhiteSpace(ProfileName.Text) || string.IsNullOrWhiteSpace(StorageUser.Text) || string.IsNullOrWhiteSpace(BranchName.Text))
        {
            Status.Text = "Заполните имя профиля, пользователя хранилища и имя новой ветки.";
            return;
        }
        if (!Regex.IsMatch(storage, @"\A[\p{L}\p{N}_. -]+\z") || storage is "." or ".." || _prefix + storage == _source.Source.Endpoint.TrimEnd('/'))
        {
            Status.Text = "Введите имя другого хранилища на том же сервере.";
            return;
        }
        IsEnabled = false;
        try
        {
            if (!string.IsNullOrWhiteSpace(AuthorsFileBox.Text) && !await ImportAuthorsAsync()) return;
            Status.Text = "Проверяем ветку в GitLab и сохраняем настройки на Ubuntu…";
            Created = await _create(new(_source.ProfileId, _source.Source.Endpoint, _source.Target.Remote, ProfileName.Text.Trim(),
                storage, StorageUser.Text.Trim(), StoragePassword.Password, BranchName.Text.Trim(), _authors,
                GitUsername.Text.Trim(), GitToken.Password), _requestId);
        }
        catch (RemoteException error)
        {
            Status.Text = error.Message;
            if (!error.IsConnectivityFailure) _requestId = Guid.NewGuid();
        }
        catch (ProtocolException error) { Status.Text = error.Code == "REQUEST_TOO_LARGE" ? "Импортируйте таблицу авторов отдельно после создания профиля." : error.Message; }
        catch (Exception error) when (error is not (OutOfMemoryException or AccessViolationException)) { Status.Text = "Не удалось получить ответ от Ubuntu. Проверьте подключение и список профилей."; }
        finally { IsEnabled = true; }
        if (Created is not null) DialogResult = true;
    }
}
