namespace ProjZ.Client.ViewModels;

public sealed class ShellViewModel
{
    public string EmptyTitle => "Нет настроенных выгрузок";
    public string EmptyDescription => "Для каждого хранилища можно настроить отдельный репозиторий и расписание.";
    public string ConnectionStatus => "Сервер не подключён";
}
