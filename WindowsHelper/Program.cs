using System.IO;
using System.Windows;

namespace LocalAIBaseTools;

internal static class Program
{
    [STAThread]
    public static int Main(string[] args)
    {
        if (args is ["--script-worker"]) return ScriptWorker.Run();
        if (args.Length > 0 && args[0].StartsWith("chrome-extension://", StringComparison.OrdinalIgnoreCase))
            return BrowserBridge.Run(args);
        bool online = args is ["--self-test", "--catalog"];
        bool testing = online || args is ["--self-test"];
        if (args.Length != 0 && !testing) return 2;
        try
        {
            var app = new Application();
            app.Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri("/WindowsHelper;component/Desktop/Theme.xaml", UriKind.Relative) });
            if (testing)
            {
                app.ShutdownMode = ShutdownMode.OnExplicitShutdown;
                app.Startup += async (_, _) =>
                {
                    try { app.Shutdown(await GuestChecks.RunAsync(online)); }
                    catch (Exception e) { Console.WriteLine("FAIL test-host " + e.GetType().Name); app.Shutdown(2); }
                };
                return app.Run();
            }
            using var instance = new Mutex(true, @"Local\LocalAIBaseTools.WindowsHelper", out bool first);
            if (!first) return 0;
            string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "LocalAIBaseTools", "WindowsHelper");
            app.ShutdownMode = ShutdownMode.OnMainWindowClose;
            return app.Run(new MainWindow(new Library(root)));
        }
        catch (Exception e)
        {
            if (testing) Console.WriteLine("FAIL startup " + e.GetType().Name);
            else MessageBox.Show(Design.Hint("Could not open WindowsHelper. Check your local app data folder.",
                "无法启动 WindowsHelper，请检查本地应用数据目录。"), "WindowsHelper", MessageBoxButton.OK, MessageBoxImage.Error);
            return 2;
        }
    }
}
