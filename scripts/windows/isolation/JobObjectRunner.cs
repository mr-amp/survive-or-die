using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace Sod.Isolation
{
    public sealed class JobRunResult
    {
        public bool TimedOut { get; internal set; }
        public int ExitCode { get; internal set; }
        public int MaximumObservedActiveProcesses { get; internal set; }
        public int ActiveProcessLimit { get; internal set; }
        public int CpuRatePercent { get; internal set; }
        public long ProcessMemoryLimitBytes { get; internal set; }
        public long JobMemoryLimitBytes { get; internal set; }
    }

    /// <summary>
    /// Starts one guest process suspended, applies hard Windows Job Object
    /// limits before resuming it, and kills every job member on timeout/close.
    /// This is intended for a trusted Hyper-V guest bootstrap, not as a host
    /// sandbox: filesystem/network boundaries and the host wall-clock watchdog
    /// must be enforced outside this helper.
    /// </summary>
    public static class JobObjectRunner
    {
        private const uint CreateSuspended = 0x00000004;
        private const uint CreateUnicodeEnvironment = 0x00000400;
        private const uint CreateNoWindow = 0x08000000;
        private const uint Infinite = 0xFFFFFFFF;
        private const uint WaitObject0 = 0x00000000;
        private const uint WaitTimeout = 0x00000102;
        private const uint JobObjectExtendedLimitInformation = 9;
        private const uint JobObjectBasicAccountingInformation = 1;
        private const uint JobObjectCpuRateControlInformation = 15;
        private const uint LimitActiveProcess = 0x00000008;
        private const uint LimitProcessMemory = 0x00000100;
        private const uint LimitJobMemory = 0x00000200;
        private const uint LimitKillOnJobClose = 0x00002000;
        private const uint CpuRateEnable = 0x00000001;
        private const uint CpuRateHardCap = 0x00000004;
        private const uint ErrorTimeout = 1460;

        [StructLayout(LayoutKind.Sequential)]
        private struct IoCounters
        {
            public ulong ReadOperationCount;
            public ulong WriteOperationCount;
            public ulong OtherOperationCount;
            public ulong ReadTransferCount;
            public ulong WriteTransferCount;
            public ulong OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct BasicLimitInformation
        {
            public long PerProcessUserTimeLimit;
            public long PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize;
            public UIntPtr MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass;
            public uint SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ExtendedLimitInformation
        {
            public BasicLimitInformation BasicLimitInformation;
            public IoCounters IoInfo;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct CpuRateControlInformation
        {
            public uint ControlFlags;
            public uint CpuRate;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct BasicAccountingInformation
        {
            public long TotalUserTime;
            public long TotalKernelTime;
            public long ThisPeriodTotalUserTime;
            public long ThisPeriodTotalKernelTime;
            public uint TotalPageFaultCount;
            public uint TotalProcesses;
            public uint ActiveProcesses;
            public uint TotalTerminatedProcesses;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct StartupInfo
        {
            public int Size;
            public string Reserved;
            public string Desktop;
            public string Title;
            public uint X;
            public uint Y;
            public uint XSize;
            public uint YSize;
            public uint XCountChars;
            public uint YCountChars;
            public uint FillAttribute;
            public uint Flags;
            public short ShowWindow;
            public short Reserved2Length;
            public IntPtr Reserved2;
            public IntPtr StandardInput;
            public IntPtr StandardOutput;
            public IntPtr StandardError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessInformation
        {
            public IntPtr Process;
            public IntPtr Thread;
            public uint ProcessId;
            public uint ThreadId;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr jobAttributes, string name);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetInformationJobObject(IntPtr job, uint informationClass, IntPtr information, uint informationLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool QueryInformationJobObject(IntPtr job, uint informationClass, IntPtr information, uint informationLength, out uint returnLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CreateProcess(string applicationName, StringBuilder commandLine,
            IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint creationFlags,
            IntPtr environment, string currentDirectory, ref StartupInfo startupInfo,
            out ProcessInformation processInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint ResumeThread(IntPtr thread);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool TerminateJobObject(IntPtr job, uint exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseHandle(IntPtr handle);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool TerminateProcess(IntPtr process, uint exitCode);

        public static JobRunResult Run(string executable, string[] arguments, string workingDirectory,
            int activeProcessLimit, long processMemoryLimitBytes, long jobMemoryLimitBytes,
            int cpuRatePercent, int timeoutMilliseconds)
        {
            Validate(executable, workingDirectory, activeProcessLimit, processMemoryLimitBytes,
                jobMemoryLimitBytes, cpuRatePercent, timeoutMilliseconds);

            string app = Path.GetFullPath(executable);
            string work = Path.GetFullPath(workingDirectory);
            string command = BuildCommandLine(app, arguments ?? new string[0]);
            IntPtr job = IntPtr.Zero;
            ProcessInformation process = new ProcessInformation();
            bool processCreated = false;
            bool assignedToJob = false;
            JobRunResult result = new JobRunResult
            {
                ActiveProcessLimit = activeProcessLimit,
                CpuRatePercent = cpuRatePercent,
                ProcessMemoryLimitBytes = processMemoryLimitBytes,
                JobMemoryLimitBytes = jobMemoryLimitBytes
            };

            try
            {
                job = CreateJobObject(IntPtr.Zero, null);
                if (job == IntPtr.Zero) throw LastError("CreateJobObject failed");
                ApplyLimits(job, activeProcessLimit, processMemoryLimitBytes, jobMemoryLimitBytes, cpuRatePercent);

                StartupInfo startup = new StartupInfo();
                startup.Size = Marshal.SizeOf(typeof(StartupInfo));
                StringBuilder mutableCommand = new StringBuilder(command);
                IntPtr environment = BuildEnvironmentBlock(work);
                bool created;
                try
                {
                    created = CreateProcess(app, mutableCommand, IntPtr.Zero, IntPtr.Zero, false,
                        CreateSuspended | CreateNoWindow | CreateUnicodeEnvironment, environment, work, ref startup, out process);
                }
                finally { Marshal.FreeHGlobal(environment); }
                if (!created) throw LastError("CreateProcess failed");
                processCreated = true;

                if (!AssignProcessToJobObject(job, process.Process)) throw LastError("AssignProcessToJobObject failed");
                assignedToJob = true;
                // Sample while the assigned process is still suspended so
                // even a very short child cannot exit before the first read.
                ObservePeakProcesses(job, result);
                uint resumeResult = ResumeThread(process.Thread);
                if (resumeResult == Infinite) throw LastError("ResumeThread failed");

                Stopwatch elapsed = Stopwatch.StartNew();
                while (true)
                {
                    ObservePeakProcesses(job, result);
                    int remaining = timeoutMilliseconds - (int)Math.Min(int.MaxValue, elapsed.ElapsedMilliseconds);
                    if (remaining <= 0)
                    {
                        result.TimedOut = true;
                        if (!TerminateJobObject(job, ErrorTimeout)) throw LastError("TerminateJobObject timed out process failed");
                        uint stopped = WaitForSingleObject(process.Process, 5000);
                        if (stopped != WaitObject0) throw new TimeoutException("Timed-out process did not terminate within the bounded grace period.");
                        break;
                    }
                    uint wait = WaitForSingleObject(process.Process, (uint)Math.Min(100, remaining));
                    if (wait == WaitObject0) break;
                    if (wait != WaitTimeout) throw LastError("WaitForSingleObject failed");
                }

                ObservePeakProcesses(job, result);
                uint exitCode;
                if (!GetExitCodeProcess(process.Process, out exitCode)) throw LastError("GetExitCodeProcess failed");
                result.ExitCode = unchecked((int)exitCode);
                return result;
            }
            finally
            {
                if (processCreated)
                {
                    if (!assignedToJob && process.Process != IntPtr.Zero)
                    {
                        TerminateProcess(process.Process, 1);
                        WaitForSingleObject(process.Process, 5000);
                    }
                    if (process.Thread != IntPtr.Zero) CloseHandle(process.Thread);
                    if (process.Process != IntPtr.Zero) CloseHandle(process.Process);
                }
                // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE also terminates detached
                // descendants when the controller exits or loses its handle.
                if (job != IntPtr.Zero) CloseHandle(job);
            }
        }

        private static void ApplyLimits(IntPtr job, int activeProcessLimit, long processMemoryLimitBytes,
            long jobMemoryLimitBytes, int cpuRatePercent)
        {
            ExtendedLimitInformation extended = new ExtendedLimitInformation();
            extended.BasicLimitInformation.LimitFlags = LimitActiveProcess | LimitProcessMemory |
                LimitJobMemory | LimitKillOnJobClose;
            extended.BasicLimitInformation.ActiveProcessLimit = (uint)activeProcessLimit;
            extended.ProcessMemoryLimit = new UIntPtr((ulong)processMemoryLimitBytes);
            extended.JobMemoryLimit = new UIntPtr((ulong)jobMemoryLimitBytes);
            SetStruct(job, JobObjectExtendedLimitInformation, extended);

            CpuRateControlInformation cpu = new CpuRateControlInformation();
            cpu.ControlFlags = CpuRateEnable | CpuRateHardCap;
            cpu.CpuRate = (uint)(cpuRatePercent * 100);
            SetStruct(job, JobObjectCpuRateControlInformation, cpu);
        }

        private static void SetStruct<T>(IntPtr job, uint informationClass, T value) where T : struct
        {
            IntPtr memory = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(T)));
            try
            {
                Marshal.StructureToPtr(value, memory, false);
                if (!SetInformationJobObject(job, informationClass, memory, (uint)Marshal.SizeOf(typeof(T))))
                    throw LastError("SetInformationJobObject failed for class " + informationClass);
            }
            finally { Marshal.FreeHGlobal(memory); }
        }

        private static void ObservePeakProcesses(IntPtr job, JobRunResult result)
        {
            BasicAccountingInformation accounting = new BasicAccountingInformation();
            IntPtr memory = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(BasicAccountingInformation)));
            try
            {
                uint returned;
                if (!QueryInformationJobObject(job, JobObjectBasicAccountingInformation, memory,
                    (uint)Marshal.SizeOf(typeof(BasicAccountingInformation)), out returned))
                    throw LastError("QueryInformationJobObject failed");
                accounting = (BasicAccountingInformation)Marshal.PtrToStructure(memory, typeof(BasicAccountingInformation));
                if (accounting.ActiveProcesses > result.MaximumObservedActiveProcesses)
                    result.MaximumObservedActiveProcesses = (int)accounting.ActiveProcesses;
            }
            finally { Marshal.FreeHGlobal(memory); }
        }

        private static void Validate(string executable, string workingDirectory, int activeProcessLimit,
            long processMemoryLimitBytes, long jobMemoryLimitBytes, int cpuRatePercent, int timeoutMilliseconds)
        {
            if (String.IsNullOrWhiteSpace(executable) || !File.Exists(executable)) throw new FileNotFoundException("Executable must be an existing guest file.", executable);
            if (String.IsNullOrWhiteSpace(workingDirectory) || !Directory.Exists(workingDirectory)) throw new DirectoryNotFoundException("Working directory must exist.");
            if (activeProcessLimit < 1 || activeProcessLimit > 32) throw new ArgumentOutOfRangeException("activeProcessLimit");
            if (processMemoryLimitBytes < 16L * 1024 * 1024 || processMemoryLimitBytes > 2L * 1024 * 1024 * 1024) throw new ArgumentOutOfRangeException("processMemoryLimitBytes");
            if (jobMemoryLimitBytes < processMemoryLimitBytes || jobMemoryLimitBytes > 4L * 1024 * 1024 * 1024) throw new ArgumentOutOfRangeException("jobMemoryLimitBytes");
            if (cpuRatePercent < 1 || cpuRatePercent > 50) throw new ArgumentOutOfRangeException("cpuRatePercent");
            if (timeoutMilliseconds < 100 || timeoutMilliseconds > 30 * 60 * 1000) throw new ArgumentOutOfRangeException("timeoutMilliseconds");
        }

        private static string BuildCommandLine(string executable, string[] arguments)
        {
            StringBuilder command = new StringBuilder(QuoteArgument(executable));
            foreach (string argument in arguments)
            {
                if (argument == null) throw new ArgumentException("Arguments cannot contain null.", "arguments");
                command.Append(' ').Append(QuoteArgument(argument));
            }
            return command.ToString();
        }

        private static IntPtr BuildEnvironmentBlock(string workingDirectory)
        {
            string systemRoot = Environment.GetEnvironmentVariable("SystemRoot");
            if (String.IsNullOrWhiteSpace(systemRoot) || !Directory.Exists(systemRoot))
                throw new InvalidOperationException("A valid guest SystemRoot is required.");
            string systemDrive = Path.GetPathRoot(systemRoot).TrimEnd('\\');
            string systemDirectory = Path.Combine(systemRoot, "System32");
            string path = systemDirectory + ";" + systemRoot + ";" + Path.Combine(systemDirectory, "Wbem");
            string[] values = new string[]
            {
                "ComSpec=" + Path.Combine(systemDirectory, "cmd.exe"),
                "OS=Windows_NT",
                "PATH=" + path,
                "SystemDrive=" + systemDrive,
                "SystemRoot=" + systemRoot,
                "TEMP=" + workingDirectory,
                "TMP=" + workingDirectory,
                "WINDIR=" + systemRoot
            };
            Array.Sort(values, StringComparer.OrdinalIgnoreCase);
            string block = String.Join("\0", values) + "\0\0";
            return Marshal.StringToHGlobalUni(block);
        }

        private static string QuoteArgument(string argument)
        {
            StringBuilder quoted = new StringBuilder();
            quoted.Append('"');
            int slashes = 0;
            foreach (char character in argument)
            {
                if (character == '\\') { slashes++; continue; }
                if (character == '"')
                {
                    quoted.Append('\\', slashes * 2 + 1).Append('"');
                    slashes = 0;
                    continue;
                }
                if (slashes > 0) quoted.Append('\\', slashes);
                slashes = 0;
                quoted.Append(character);
            }
            if (slashes > 0) quoted.Append('\\', slashes * 2);
            quoted.Append('"');
            return quoted.ToString();
        }

        private static Win32Exception LastError(string message)
        {
            return new Win32Exception(Marshal.GetLastWin32Error(), message);
        }
    }
}
