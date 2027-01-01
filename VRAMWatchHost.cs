using System;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Language;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("PUBG VRAMWatch")]
[assembly: AssemblyProduct("PUBG VRAMWatch")]
[assembly: AssemblyDescription("Desktop launcher for PUBG VRAMWatch")]
[assembly: AssemblyVersion("1.0.0.0")]

internal static class VramWatchHost
{
    [DllImport("kernel32.dll")]
    private static extern bool AttachConsole(uint processId);

    [DllImport("kernel32.dll")]
    private static extern bool AllocConsole();

    [STAThread]
    private static int Main(string[] args)
    {
        bool observe = args.Length == 1 && args[0] == "--observe";
        bool selfTest = args.Length == 1 && args[0] == "--self-test";
        if (observe || selfTest)
        {
            if (!AttachConsole(uint.MaxValue))
                AllocConsole();
        }

        try
        {
            if (args.Length != 0 && !observe && !selfTest)
                throw new ArgumentException("Usage: PUBG-VRAMWatch.exe [--observe]");

            string source;
            using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("PUBG-VRAMWatch.ps1"))
            {
                if (stream == null)
                    throw new InvalidOperationException("The embedded VRAMWatch script was not found.");
                using (var reader = new StreamReader(stream, true))
                    source = reader.ReadToEnd();
            }

            using (Runspace runspace = RunspaceFactory.CreateRunspace())
            {
                runspace.ApartmentState = ApartmentState.STA;
                runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                runspace.Open();
                if (selfTest)
                {
                    Token[] tokens;
                    ParseError[] errors;
                    Parser.ParseInput(source, out tokens, out errors);
                    if (errors.Length != 0)
                        throw new InvalidOperationException(errors[0].Message);
                    CheckStartup(runspace, source, false);
                    CheckStartup(runspace, source, true);
                    Console.WriteLine("VRAMWatch installed and observation startup checks passed.");
                    return 0;
                }
                using (PowerShell shell = PowerShell.Create())
                {
                    shell.Runspace = runspace;
                    ConfigureLaunch(shell, source, observe);
                    shell.Invoke();
                    if (shell.HadErrors)
                        throw new InvalidOperationException(shell.Streams.Error[0].ToString());
                }
            }
            return 0;
        }
        catch (Exception error)
        {
            if (selfTest)
                Console.Error.WriteLine(error.ToString());
            else
                MessageBox.Show(error.Message, "PUBG VRAMWatch", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    private static void ConfigureLaunch(PowerShell shell, string source, bool observe)
    {
        shell.AddScript(source).AddParameter("LaunchWithSteam");
        if (observe)
        {
            shell.AddParameter("Observe").AddParameter("Portable")
                .AddParameter("PackagedRoot", AppDomain.CurrentDomain.BaseDirectory);
        }
    }

    private static void CheckStartup(Runspace runspace, string source, bool observe)
    {
        using (PowerShell shell = PowerShell.Create())
        {
            shell.Runspace = runspace;
            ConfigureLaunch(shell, source, observe);
            shell.AddParameter("PackagedSelfTest");
            var results = shell.Invoke();
            if (shell.HadErrors)
                throw new InvalidOperationException(shell.Streams.Error[0].ToString());
            foreach (PSObject item in results)
                if (item.ToString() == "VRAMWatch startup initialized.")
                    return;
            throw new InvalidOperationException("The embedded script did not reach startup.");
        }
    }
}
