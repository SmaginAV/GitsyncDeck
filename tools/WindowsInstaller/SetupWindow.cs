using System;
using System.Drawing;
using System.IO;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace ProjZ.Setup
{
    internal sealed class SetupWindow : Form
    {
        private readonly TextBox destination = new TextBox();
        private readonly Button browse = new Button();
        private readonly Button install = new Button();
        private readonly Label preview = new Label();
        private readonly Label status = new Label();
        private readonly ProgressBar progress = new ProgressBar();
        private readonly ToolTip hint = new ToolTip();
        private bool installing;
        private bool installed;

        internal SetupWindow()
        {
            SuspendLayout();
            Text = "Установка — Выгрузка 1С в GitLab";
            Name = "SetupWindow";
            AutoScaleDimensions = new SizeF(96, 96);
            AutoScaleMode = AutoScaleMode.Dpi;
            Font = new Font("Segoe UI", 10);
            BackColor = Color.White;
            ForeColor = Color.FromArgb(30, 48, 57);
            ClientSize = new Size(620, 370);
            MinimumSize = new Size(495, 385);
            StartPosition = FormStartPosition.CenterScreen;
            MaximizeBox = false;

            var layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 3, ColumnCount = 1 };
            layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 69));
            layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 66));
            Controls.Add(layout);

            layout.Controls.Add(new Label {
                Text = "Выгрузка 1С в GitLab",
                Font = new Font("Segoe UI", 17, FontStyle.Bold),
                Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft,
                Padding = new Padding(23, 0, 0, 0), Margin = Padding.Empty,
                ForeColor = Color.White, BackColor = Color.FromArgb(32, 55, 65)
            }, 0, 0);

            var body = new TableLayoutPanel {
                Dock = DockStyle.Fill, Margin = Padding.Empty, Padding = new Padding(24, 17, 24, 0),
                ColumnCount = 2, RowCount = 6
            };
            body.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            body.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 103));
            foreach (int height in new[] { 25, 38, 28, 43, 16 })
                body.RowStyles.Add(new RowStyle(SizeType.Absolute, height));
            body.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            layout.Controls.Add(body, 0, 1);

            var label = new Label {
                Text = "&Каталог установки", UseMnemonic = true, TabIndex = 0,
                Font = new Font(Font, FontStyle.Bold), Dock = DockStyle.Fill, Margin = Padding.Empty
            };
            body.Controls.Add(label, 0, 0);
            destination.Name = "DestinationPath";
            destination.AccessibleName = "Каталог установки";
            destination.Anchor = AnchorStyles.Left | AnchorStyles.Right;
            destination.Margin = new Padding(0, 0, 8, 0);
            destination.TabIndex = 1;
            destination.TextChanged += delegate { UpdatePreview(); };
            body.Controls.Add(destination, 0, 1);
            browse.Name = "BrowseFolder";
            browse.Text = "Обзор…";
            browse.Dock = DockStyle.Fill;
            browse.Margin = new Padding(0, 2, 0, 2);
            browse.TabIndex = 2;
            browse.Click += BrowseClicked;
            body.Controls.Add(browse, 1, 1);

            preview.Name = "DestinationPreview";
            preview.Dock = DockStyle.Fill;
            preview.TextAlign = ContentAlignment.MiddleLeft;
            preview.AutoEllipsis = true;
            preview.UseMnemonic = false;
            preview.Margin = Padding.Empty;
            body.Controls.Add(preview, 0, 2);
            body.SetColumnSpan(preview, 2);
            var details = new Label {
                Text = "В выбранном каталоге появятся папка программы, шаблон авторов и ярлык для запуска.",
                Dock = DockStyle.Fill, Margin = Padding.Empty, ForeColor = Color.FromArgb(64, 82, 91)
            };
            body.Controls.Add(details, 0, 3);
            body.SetColumnSpan(details, 2);

            progress.Name = "InstallProgress";
            progress.AccessibleName = "Ход установки";
            progress.Dock = DockStyle.Fill;
            progress.Margin = new Padding(0, 3, 0, 3);
            progress.Visible = false;
            body.Controls.Add(progress, 0, 4);
            body.SetColumnSpan(progress, 2);
            status.Name = "InstallStatus";
            status.Dock = DockStyle.Fill;
            status.Margin = new Padding(0, 4, 0, 0);
            status.UseMnemonic = false;
            status.AutoEllipsis = true;
            body.Controls.Add(status, 0, 5);
            body.SetColumnSpan(status, 2);

            var footer = new Panel {
                Dock = DockStyle.Fill, Padding = new Padding(24, 12, 24, 16),
                Margin = Padding.Empty, BackColor = Color.FromArgb(243, 246, 247)
            };
            layout.Controls.Add(footer, 0, 2);
            install.Name = "InstallButton";
            install.Text = "Установить";
            install.Dock = DockStyle.Right;
            install.Width = 138;
            install.BackColor = Color.FromArgb(16, 104, 100);
            install.ForeColor = Color.White;
            install.FlatStyle = FlatStyle.Flat;
            install.FlatAppearance.BorderSize = 0;
            install.Click += InstallClicked;
            footer.Controls.Add(install);
            AcceptButton = install;
            destination.Text = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "ProjZ");
            ResumeLayout(true);
        }

        private string SelectedPath()
        {
            string value = Environment.ExpandEnvironmentVariables(destination.Text.Trim().Trim('"'));
            if (string.IsNullOrWhiteSpace(value) || !Path.IsPathRooted(value) || Path.GetPathRoot(value).Length < 3)
                throw new ArgumentException("Введите полный путь к каталогу или выберите его кнопкой «Обзор…».");
            return Path.GetFullPath(value);
        }

        private void UpdatePreview()
        {
            try { preview.Text = "Папка программы: " + Path.Combine(SelectedPath(), InstallerPayload.ProductFolder); }
            catch (Exception) { preview.Text = ""; }
            hint.SetToolTip(preview, preview.Text);
            if (!installed && !installing) SetStatus("", ForeColor);
        }

        private void BrowseClicked(object sender, EventArgs e)
        {
            using (var dialog = new FolderBrowserDialog())
            {
                dialog.Description = "Выберите каталог для папки программы, шаблона авторов и ярлыка.";
                string path;
                try { path = SelectedPath(); }
                catch (Exception) { path = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile); }
                while (!string.IsNullOrEmpty(path) && !Directory.Exists(path))
                    path = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(path)) dialog.SelectedPath = path;
                if (dialog.ShowDialog(this) == DialogResult.OK) destination.Text = dialog.SelectedPath;
            }
        }

        private async void InstallClicked(object sender, EventArgs e)
        {
            if (installed) { Close(); return; }
            if (installing) return;
            try
            {
                string path = SelectedPath();
                installing = true;
                destination.Enabled = browse.Enabled = install.Enabled = false;
                progress.Value = 0;
                progress.Visible = true;
                SetStatus("Распаковка файлов…", ForeColor);
                IProgress<int> updates = new Progress<int>(delegate(int percent) {
                    if (installing) progress.Value = Math.Max(0, Math.Min(100, percent));
                });
                await Task.Run(delegate { InstallerPayload.Install(path, updates.Report); });
                installed = true;
                progress.Value = 100;
                SetStatus("Готово. Для запуска откройте ярлык в выбранном каталоге.", Color.FromArgb(16, 104, 70));
                install.Text = "Закрыть";
            }
            catch (Exception error)
            {
                progress.Visible = false;
                SetStatus(error.Message, Color.FromArgb(154, 43, 35));
            }
            finally
            {
                installing = false;
                install.Enabled = true;
                destination.Enabled = browse.Enabled = !installed;
                if (installed) install.Focus();
                else destination.Focus();
            }
        }

        private void SetStatus(string text, Color color)
        {
            status.ForeColor = color;
            status.Text = text;
            hint.SetToolTip(status, text);
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            base.OnFormClosing(e);
            if (installing && e.CloseReason == CloseReason.UserClosing)
            {
                e.Cancel = true;
                SetStatus("Дождитесь окончания распаковки перед закрытием окна.", ForeColor);
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) hint.Dispose();
            base.Dispose(disposing);
        }
    }
}
