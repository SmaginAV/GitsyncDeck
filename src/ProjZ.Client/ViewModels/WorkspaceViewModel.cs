using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using ProjZ.Client.Protocol;

namespace ProjZ.Client.ViewModels;

public sealed class WorkspaceViewModel : INotifyPropertyChanged
{
    public ObservableCollection<ProfileSnapshot> Profiles { get; } = [];
    private string _connectionStatus = "Сервер не подключён", _mode = "Подключите и подготовьте сервер.",
        _next = "Расписание не загружено.", _operation = "Выберите профиль.", _journal = "", _message = "Настройте подключение к Ubuntu.";
    public string ConnectionStatus { get => _connectionStatus; set { _connectionStatus = value; Changed(); } }
    public string ExecutionModeText { get => _mode; set { _mode = value; Changed(); } }
    public string NextRunText { get => _next; set { _next = value; Changed(); } }
    public string OperationText { get => _operation; set { _operation = value; Changed(); } }
    public string JournalText { get => _journal; set { _journal = value; Changed(); } }
    public string Message { get => _message; set { _message = value; Changed(); } }
    internal static string? HistoryContinuation(ProfileState? state)
    {
        if (state is null || state.LastExportedVersion == 0) return null;
        var exported = state.LastExportedVersion;
        if (state.LastPublishedVersion < exported)
            return $"Начальная версия зафиксирована. При следующем запуске служба сначала отправит подготовленные коммиты по версию {exported} включительно.";
        return $"В Git подтверждена версия {exported}. При следующем запуске служба проверит, появилась ли версия {exported + 1}.";
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new(name));
}
