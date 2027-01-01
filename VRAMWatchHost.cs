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
                using (PowerShell shell = PowerShell.Create())
                {
                    shell.Runspace = runspace;
                    if (selfTest)
                    {
                        Token[] tokens;
                        ParseError[] errors;
                        Parser.ParseInput(source, out tokens, out errors);
                        if (errors.Length != 0)
                            throw new InvalidOperationException(errors[0].Message);
                        shell.AddScript("Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop; " +
                            "Get-Command Get-CimInstance -ErrorAction Stop | Out-Null");
                    }
                    else
                    {
                        shell.AddScript(source).AddParameter("LaunchWithSteam");
                        if (observe)
                        {
                            shell.AddParameter("Observe").AddParameter("Portable")
                                .AddParameter("PackagedRoot", AppDomain.CurrentDomain.BaseDirectory);
                        }
                    }

                    shell.Invoke();
                    if (shell.HadErrors)
                        throw new InvalidOperationException(shell.Streams.Error[0].ToString());
                    if (selfTest)
                        Console.WriteLine("VRAMWatch embedded PowerShell host passed.");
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
}
