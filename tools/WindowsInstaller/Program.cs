using System;
using System.Windows.Forms;

namespace ProjZ.Setup
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            using (var window = new SetupWindow())
                Application.Run(window);
        }
    }
}
