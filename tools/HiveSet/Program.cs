using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using DiscUtils.Registry;

if (args.Length == 1 && args[0] == "--self-test")
{
    return SelfTest();
}

if (args.Length == 3 && args[1] == "--hold")
{
    // HiveSet SYSTEM --hold PATTERNS: set matching automatic services to
    // disabled and print "name<TAB>old start" for each one changed.
    using var holdStream = File.Open(args[0], FileMode.Open, FileAccess.ReadWrite, FileShare.None);
    using var holdHive = new RegistryHive(holdStream);
    var held = HoldServices(holdHive, File.ReadAllLines(args[2]));
    if (held == null)
    {
        return 1;
    }
    holdStream.Flush();
    foreach (var line in held)
    {
        Console.Out.Write(line + "\n");
    }
    return 0;
}

if (args.Length == 4 && args[1] == "--timezone")
{
    // HiveSet SYSTEM --timezone SOFTWARE NAME: set the Windows time zone from
    // the definition under Time Zones\NAME in the SOFTWARE hive.
    using var softStream = File.Open(args[2], FileMode.Open, FileAccess.Read, FileShare.Read);
    using var softHive = new RegistryHive(softStream);
    using var sysStream = File.Open(args[0], FileMode.Open, FileAccess.ReadWrite, FileShare.None);
    using var sysHive = new RegistryHive(sysStream);
    var bias = SetTimeZone(sysHive, softHive, args[3], DateTime.UtcNow);
    if (bias == null)
    {
        return 1;
    }
    sysStream.Flush();
    Console.Out.Write($"{args[3]}\t{bias}\n");
    return 0;
}

if (args.Length != 1)
{
    Console.Error.WriteLine("usage: HiveSet HIVE < records");
    Console.Error.WriteLine("       HiveSet SYSTEM --hold PATTERNS");
    Console.Error.WriteLine("       HiveSet SYSTEM --timezone SOFTWARE NAME");
    return 2;
}

using (var stream = File.Open(args[0], FileMode.Open, FileAccess.ReadWrite, FileShare.None))
using (var hive = new RegistryHive(stream))
{
    var code = Apply(hive, Console.OpenStandardInput());
    if (code != 0)
    {
        return code;
    }
    stream.Flush();
}

return 0;

static int Apply(RegistryHive hive, Stream input)
{
    while (true)
    {
        var key = ReadField(input, out var eof, out var truncated);
        if (eof)
        {
            break;
        }
        var name = ReadField(input, out _, out var nameTruncated);
        var type = ReadField(input, out _, out var typeTruncated);
        var data = ReadField(input, out _, out var dataTruncated);
        if (truncated || nameTruncated || typeTruncated || dataTruncated || name == null || type == null || data == null)
        {
            Console.Error.WriteLine("truncated registry record");
            return 1;
        }

        // An offline SYSTEM hive has no CurrentControlSet link. Use the set it boots.
        if (key.StartsWith(@"CurrentControlSet\", StringComparison.OrdinalIgnoreCase))
        {
            key = $"ControlSet{CurrentControlSet(hive):000}" + key.Substring("CurrentControlSet".Length);
        }
        // Creating a key makes DiscUtils copy the parent's security
        // descriptor through Windows-only ACL classes, which throw on Linux.
        // Only keys Windows already has can be written.
        var node = hive.Root.OpenSubKey(key);
        if (node == null)
        {
            Console.Error.WriteLine($"registry key {key} is not in the hive; HiveSet writes only keys that exist");
            return 1;
        }
        if (type == "sz")
        {
            node.SetValue(name, data, RegistryValueType.String);
        }
        else if (type == "dword")
        {
            if (!uint.TryParse(data, out var dword))
            {
                Console.Error.WriteLine("registry dword is not a number");
                return 1;
            }
            node.SetValue(name, unchecked((int)dword), RegistryValueType.Dword);
        }
        else
        {
            Console.Error.WriteLine("unknown registry type");
            return 1;
        }
    }
    return 0;
}

// Automatic services whose name matches a pattern are set to disabled (Start 4).
// Only the current control set is changed. A service that is not automatic is
// left alone, so a second run reports nothing for a service already held.
static List<string>? HoldServices(RegistryHive hive, string[] patterns)
{
    var rules = new List<Regex>();
    foreach (var raw in patterns)
    {
        var text = raw.Trim();
        if (text.Length == 0 || text.StartsWith('#'))
        {
            continue;
        }
        rules.Add(new Regex(text, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant));
    }
    var services = hive.Root.OpenSubKey($"ControlSet{CurrentControlSet(hive):000}\\Services");
    if (services == null)
    {
        Console.Error.WriteLine("The SYSTEM hive has no Services key");
        return null;
    }
    var held = new List<string>();
    foreach (var name in services.GetSubKeyNames().OrderBy(n => n, StringComparer.OrdinalIgnoreCase))
    {
        if (!rules.Any(rule => rule.IsMatch(name)))
        {
            continue;
        }
        var key = services.OpenSubKey(name);
        var start = key?.GetValue("Start");
        var kind = key?.GetValue("Type");
        var startNumber = start is int s ? s : start is uint su ? (int)su : -1;
        var typeNumber = kind is int k ? k : kind is uint ku ? (int)ku : 0;
        // Start 2 is automatic. Type bits 0x10 and 0x20 are Win32 services, not drivers.
        if (key == null || startNumber != 2 || (typeNumber & 0x30) == 0)
        {
            continue;
        }
        key.SetValue("Start", 4, RegistryValueType.Dword);
        held.Add($"{name}\t{startNumber}");
    }
    return held;
}

static int CurrentControlSet(RegistryHive hive)
{
    var current = hive.Root.OpenSubKey("Select")?.GetValue("Current");
    return current is int i ? i : current is uint u ? (int)u : 1;
}

// Copy a zone from the SOFTWARE hive's Time Zones list into the SYSTEM hive,
// as Windows does when the zone is picked. Windows reads the RTC as local time
// in this zone from the first boot. Returns the bias in force now, in minutes.
static int? SetTimeZone(RegistryHive system, RegistryHive software, string name, DateTime utcNow)
{
    var zone = software.Root.OpenSubKey($@"Microsoft\Windows NT\CurrentVersion\Time Zones\{name}");
    if (zone?.GetValue("TZI") is not byte[] tzi || tzi.Length < 44)
    {
        Console.Error.WriteLine($"Time zone '{name}' is not in the SOFTWARE hive");
        return null;
    }
    var target = system.Root.OpenSubKey($@"ControlSet{CurrentControlSet(system):000}\Control\TimeZoneInformation");
    if (target == null)
    {
        Console.Error.WriteLine("The SYSTEM hive has no TimeZoneInformation key");
        return null;
    }
    // TZI is a REG_TZI_FORMAT: three biases, then the standard and daylight SYSTEMTIME rules.
    var bias = BitConverter.ToInt32(tzi, 0);
    var standardBias = BitConverter.ToInt32(tzi, 4);
    var daylightBias = BitConverter.ToInt32(tzi, 8);
    var standardStart = tzi[12..28];
    var daylightStart = tzi[28..44];
    var standardName = zone.GetValue("MUI_Std") as string ?? zone.GetValue("Std") as string ?? name;
    var daylightName = zone.GetValue("MUI_Dlt") as string ?? zone.GetValue("Dlt") as string ?? name;
    var active = bias + (InDaylight(utcNow, bias, daylightBias, standardStart, daylightStart) ? daylightBias : standardBias);

    target.SetValue("Bias", bias, RegistryValueType.Dword);
    target.SetValue("StandardBias", standardBias, RegistryValueType.Dword);
    target.SetValue("DaylightBias", daylightBias, RegistryValueType.Dword);
    target.SetValue("StandardStart", standardStart, RegistryValueType.Binary);
    target.SetValue("DaylightStart", daylightStart, RegistryValueType.Binary);
    target.SetValue("StandardName", standardName, RegistryValueType.String);
    target.SetValue("DaylightName", daylightName, RegistryValueType.String);
    target.SetValue("TimeZoneKeyName", name, RegistryValueType.String);
    target.SetValue("DynamicDaylightTimeDisabled", 0, RegistryValueType.Dword);
    target.SetValue("ActiveTimeBias", active, RegistryValueType.Dword);
    return active;
}

// A TZI rule is a SYSTEMTIME: month, day of week, week of the month (5 is the
// last), hour and minute. Returns the local time it falls on in YEAR.
static DateTime? Transition(byte[] rule, int year)
{
    int Field(int index) => BitConverter.ToUInt16(rule, index * 2);
    var month = Field(1);
    if (month == 0)
    {
        return null;
    }
    var first = new DateTime(year, month, 1);
    var day = 1 + ((Field(2) - (int)first.DayOfWeek + 7) % 7) + (Field(3) - 1) * 7;
    while (day > DateTime.DaysInMonth(year, month))
    {
        day -= 7;
    }
    return new DateTime(year, month, day, Field(4), Field(5), 0);
}

static bool InDaylight(DateTime utc, int bias, int daylightBias, byte[] standardStart, byte[] daylightStart)
{
    // Work in local standard time. Daylight starts at a standard-time hour and
    // ends at a daylight-time hour, which is DaylightBias minutes off standard.
    var local = utc.AddMinutes(-bias);
    var start = Transition(daylightStart, local.Year);
    var end = Transition(standardStart, local.Year)?.AddMinutes(daylightBias);
    if (start == null || end == null)
    {
        return false;
    }
    // In the southern hemisphere daylight time spans the new year.
    return start < end
        ? local >= start && local < end
        : local >= start || local < end;
}

static bool IsDword(object? value, int expected)
{
    return value is int number && number == expected
        || value is uint unsigned && unsigned == (uint)expected;
}

static void WriteField(Stream output, string value)
{
    var bytes = Encoding.UTF8.GetBytes(value);
    output.Write(bytes);
    output.WriteByte(0);
}

// RegistryHive.Create builds a Windows ACL, which Linux rejects. The plant
// opens an existing hive, so the self-test builds that empty hive without an ACL.
static RegistryHive CreateEmptyHive(Stream stream)
{
    const BindingFlags inst = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
    var asm = typeof(RegistryHive).Assembly;
    var binHeaderType = asm.GetType("DiscUtils.Registry.BinHeader")!;
    var hiveHeaderType = asm.GetType("DiscUtils.Registry.HiveHeader")!;
    var keyNodeType = asm.GetType("DiscUtils.Registry.KeyNodeCell")!;
    var flagsType = asm.GetType("DiscUtils.Registry.RegistryKeyFlags")!;

    var binHeader = Activator.CreateInstance(binHeaderType)!;
    binHeaderType.GetField("FileOffset")!.SetValue(binHeader, 0);
    binHeaderType.GetField("BinSize")!.SetValue(binHeader, 4 * 1024);
    var hiveHeader = Activator.CreateInstance(hiveHeaderType)!;
    hiveHeaderType.GetField("Length")!.SetValue(hiveHeader, 4 * 1024);

    var hiveSize = (int)hiveHeaderType.GetProperty("Size")!.GetValue(hiveHeader)!;
    var buffer = new byte[hiveSize];
    hiveHeaderType.GetMethod("WriteTo")!.Invoke(hiveHeader, new object[] { buffer, 0 });
    stream.Position = 0;
    stream.Write(buffer, 0, buffer.Length);

    var binHeaderSize = (int)binHeaderType.GetProperty("Size")!.GetValue(binHeader)!;
    buffer = new byte[binHeaderSize];
    binHeaderType.GetMethod("WriteTo")!.Invoke(binHeader, new object[] { buffer, 0 });
    stream.Position = 4 * 1024;
    stream.Write(buffer, 0, buffer.Length);
    buffer = new byte[4];
    BitConverter.TryWriteBytes(buffer, (int)binHeaderType.GetField("BinSize")!.GetValue(binHeader)! - binHeaderSize);
    stream.Write(buffer, 0, buffer.Length);
    stream.Position = 8 * 1024 - 1;
    stream.WriteByte(0);

    var hive = new RegistryHive(stream);
    var root = Activator.CreateInstance(keyNodeType, "root", -1)!;
    var flags = Convert.ToInt32(Enum.Parse(flagsType, "Normal")) | Convert.ToInt32(Enum.Parse(flagsType, "Root"));
    keyNodeType.GetField("Flags")!.SetValue(root, Enum.ToObject(flagsType, flags));
    typeof(RegistryHive).GetMethod("UpdateCell", inst)!.Invoke(hive, new object[] { root, true });
    hiveHeaderType.GetField("RootCell")!.SetValue(hiveHeader, (int)keyNodeType.GetProperty("Index")!.GetValue(root)!);

    buffer = new byte[hiveSize];
    hiveHeaderType.GetMethod("WriteTo")!.Invoke(hiveHeader, new object[] { buffer, 0 });
    stream.Position = 0;
    stream.Write(buffer, 0, buffer.Length);
    var liveHeader = typeof(RegistryHive).GetField("_header", inst)!.GetValue(hive)!;
    hiveHeaderType.GetField("RootCell")!.SetValue(liveHeader, hiveHeaderType.GetField("RootCell")!.GetValue(hiveHeader));
    return hive;
}

static RegistryKey AddKey(RegistryKey parent, string name)
{
    const BindingFlags inst = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
    var keyType = typeof(RegistryKey);
    var cell = keyType.GetField("_cell", inst)!.GetValue(parent)!;
    var hive = (RegistryHive)keyType.GetField("_hive", inst)!.GetValue(parent)!;
    var parentIndex = (int)cell.GetType().GetProperty("Index")!.GetValue(cell)!;
    var keyNodeType = typeof(RegistryHive).Assembly.GetType("DiscUtils.Registry.KeyNodeCell")!;
    var child = Activator.CreateInstance(keyNodeType, name, parentIndex)!;
    typeof(RegistryHive).GetMethod("UpdateCell", inst)!.Invoke(hive, new object[] { child, true });
    var index = (int)keyNodeType.GetProperty("Index")!.GetValue(child)!;
    keyType.GetMethod("LinkSubKey", inst)!.Invoke(parent, new object[] { name, index });
    return (RegistryKey)Activator.CreateInstance(keyType, inst, binder: null, new object[] { hive, child }, culture: null)!;
}

static RegistryKey EnsurePath(RegistryHive hive, string path)
{
    var key = hive.Root;
    foreach (var part in path.Split('\\'))
    {
        key = key.OpenSubKey(part) ?? AddKey(key, part);
    }
    return key;
}

static int SelfTest()
{
    var path = Path.Combine(Path.GetTempPath(), "lab-hive-set-test.hive");
    File.Delete(path);
    using (var stream = File.Create(path))
    using (var hive = CreateEmptyHive(stream))
    {
        EnsurePath(hive, @"Microsoft\Windows\CurrentVersion\RunOnce")
            .SetValue("Other", "keep-me", RegistryValueType.String);
        EnsurePath(hive, @"Microsoft\Windows NT\CurrentVersion\Winlogon");
        stream.Flush();
    }

    var payload = new MemoryStream();
    WriteField(payload, @"Microsoft\Windows\CurrentVersion\RunOnce");
    WriteField(payload, "VBoxGuestAdditions");
    WriteField(payload, "sz");
    WriteField(payload, @"powershell.exe -File C:\Windows\Temp\vbox-ga\install-guest-additions.ps1");
    WriteField(payload, @"Microsoft\Windows NT\CurrentVersion\Winlogon");
    WriteField(payload, "AutoAdminLogon");
    WriteField(payload, "sz");
    WriteField(payload, "1");
    WriteField(payload, @"Microsoft\Windows NT\CurrentVersion\Winlogon");
    WriteField(payload, "DefaultUserName");
    WriteField(payload, "sz");
    WriteField(payload, "LabAdmin");
    WriteField(payload, @"Microsoft\Windows NT\CurrentVersion\Winlogon");
    WriteField(payload, "AutoLogonCount");
    WriteField(payload, "dword");
    WriteField(payload, "1");
    payload.Position = 0;

    using (var stream = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
    using (var hive = new RegistryHive(stream))
    {
        if (Apply(hive, payload) != 0)
        {
            return 1;
        }
        stream.Flush();
    }

    using (var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read))
    using (var hive = new RegistryHive(stream))
    {
        var run = hive.Root.OpenSubKey(@"Microsoft\Windows\CurrentVersion\RunOnce");
        var win = hive.Root.OpenSubKey(@"Microsoft\Windows NT\CurrentVersion\Winlogon");
        var command = run?.GetValue("VBoxGuestAdditions") as string;
        if (run?.GetValue("Other") as string != "keep-me"
            || command == null
            || !command.Contains("install-guest-additions.ps1", StringComparison.Ordinal)
            || win?.GetValue("AutoAdminLogon") as string != "1"
            || win.GetValue("DefaultUserName") as string != "LabAdmin"
            || !IsDword(win.GetValue("AutoLogonCount"), 1))
        {
            Console.Error.WriteLine("hive self-test failed");
            return 1;
        }
    }

    using (var stream = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
    using (var hive = new RegistryHive(stream))
    {
        var missing = new MemoryStream();
        WriteField(missing, @"LabKit");
        WriteField(missing, "BuildDate");
        WriteField(missing, "sz");
        WriteField(missing, "x");
        missing.Position = 0;
        if (Apply(hive, missing) == 0)
        {
            Console.Error.WriteLine("hive self-test failed: a missing key was accepted");
            return 1;
        }
    }

    File.Delete(path);
    return HoldSelfTest();
}

static int HoldSelfTest()
{
    var path = Path.Combine(Path.GetTempPath(), "lab-hive-hold-test.hive");
    File.Delete(path);
    using (var stream = File.Create(path))
    using (var hive = CreateEmptyHive(stream))
    {
        EnsurePath(hive, "Select").SetValue("Current", 1, RegistryValueType.Dword);
        void Service(string name, int start, int type)
        {
            var key = EnsurePath(hive, $"ControlSet001\\Services\\{name}");
            key.SetValue("Start", start, RegistryValueType.Dword);
            key.SetValue("Type", type, RegistryValueType.Dword);
        }
        Service("MSSQLSERVER", 2, 16);
        Service("SMS_EXECUTIVE", 2, 16);
        Service("SQLBrowser", 3, 16);
        Service("MSSQLdriver", 2, 1);
        Service("Spooler", 2, 16);
        stream.Flush();
    }
    var patterns = Path.Combine(Path.GetTempPath(), "lab-hive-hold-patterns.txt");
    File.WriteAllLines(patterns, new[] { "# comment", "^MSSQL", "^SQLBrowser$", "^SMS_" });

    List<string>? first;
    List<string>? second;
    using (var stream = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
    using (var hive = new RegistryHive(stream))
    {
        first = HoldServices(hive, File.ReadAllLines(patterns));
        stream.Flush();
    }
    using (var stream = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
    using (var hive = new RegistryHive(stream))
    {
        second = HoldServices(hive, File.ReadAllLines(patterns));
        stream.Flush();
    }
    using (var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read))
    using (var hive = new RegistryHive(stream))
    {
        int StartOf(string name) =>
            hive.Root.OpenSubKey($"ControlSet001\\Services\\{name}")?.GetValue("Start") is int v ? v : -1;
        if (first == null || second == null
            || !first.SequenceEqual(new[] { "MSSQLSERVER\t2", "SMS_EXECUTIVE\t2" })
            || second.Count != 0
            || StartOf("MSSQLSERVER") != 4
            || StartOf("SMS_EXECUTIVE") != 4
            || StartOf("SQLBrowser") != 3
            || StartOf("MSSQLdriver") != 2
            || StartOf("Spooler") != 2)
        {
            Console.Error.WriteLine("hold self-test failed");
            return 1;
        }
    }
    File.Delete(path);
    File.Delete(patterns);
    return TimeZoneSelfTest();
}

static int TimeZoneSelfTest()
{
    var softPath = Path.Combine(Path.GetTempPath(), "lab-hive-tz-software.hive");
    var sysPath = Path.Combine(Path.GetTempPath(), "lab-hive-tz-system.hive");
    File.Delete(softPath);
    File.Delete(sysPath);
    // AUS Eastern Standard Time as Windows Server ships it.
    var tzi = Convert.FromHexString(
        "a8fdffff00000000c4ffffff0000040000000100030000000000000000000a00000001000200000000000000");
    using (var stream = File.Create(softPath))
    using (var hive = CreateEmptyHive(stream))
    {
        var zone = EnsurePath(hive, @"Microsoft\Windows NT\CurrentVersion\Time Zones\AUS Eastern Standard Time");
        zone.SetValue("TZI", tzi, RegistryValueType.Binary);
        zone.SetValue("MUI_Std", "@tzres.dll,-672", RegistryValueType.String);
        zone.SetValue("MUI_Dlt", "@tzres.dll,-671", RegistryValueType.String);
        stream.Flush();
    }
    using (var stream = File.Create(sysPath))
    using (var hive = CreateEmptyHive(stream))
    {
        EnsurePath(hive, "Select").SetValue("Current", 1, RegistryValueType.Dword);
        var tz = EnsurePath(hive, @"ControlSet001\Control\TimeZoneInformation");
        tz.SetValue("Bias", 480, RegistryValueType.Dword);
        tz.SetValue("TimeZoneKeyName", "Pacific Standard Time", RegistryValueType.String);
        EnsurePath(hive, @"ControlSet001\Services\W32Time\Parameters")
            .SetValue("Type", "NT5DS", RegistryValueType.String);
        stream.Flush();
    }

    // Sydney daylight time ends 16:00 UTC on 4 April 2026 and starts 16:00 UTC on 3 October 2026.
    var cases = new (DateTime Utc, int Bias)[]
    {
        (new DateTime(2026, 12, 7, 8, 0, 0, DateTimeKind.Utc), -660),
        (new DateTime(2026, 7, 1, 0, 0, 0, DateTimeKind.Utc), -600),
        (new DateTime(2026, 4, 4, 15, 59, 0, DateTimeKind.Utc), -660),
        (new DateTime(2026, 4, 4, 16, 1, 0, DateTimeKind.Utc), -600),
        (new DateTime(2026, 10, 3, 15, 59, 0, DateTimeKind.Utc), -600),
        (new DateTime(2026, 10, 3, 16, 1, 0, DateTimeKind.Utc), -660),
    };
    using (var soft = File.Open(softPath, FileMode.Open, FileAccess.Read, FileShare.Read))
    using (var softHive = new RegistryHive(soft))
    using (var sys = File.Open(sysPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
    using (var sysHive = new RegistryHive(sys))
    {
        foreach (var (utc, want) in cases)
        {
            if (SetTimeZone(sysHive, softHive, "AUS Eastern Standard Time", utc) != want)
            {
                Console.Error.WriteLine($"time zone self-test failed at {utc:u}");
                return 1;
            }
        }
        if (SetTimeZone(sysHive, softHive, "No Such Zone", cases[0].Utc) != null)
        {
            Console.Error.WriteLine("time zone self-test accepted a missing zone");
            return 1;
        }
        var payload = new MemoryStream();
        WriteField(payload, @"CurrentControlSet\Services\W32Time\Parameters");
        WriteField(payload, "Type");
        WriteField(payload, "sz");
        WriteField(payload, "NoSync");
        payload.Position = 0;
        if (Apply(sysHive, payload) != 0)
        {
            return 1;
        }
        sys.Flush();
    }
    using (var stream = File.Open(sysPath, FileMode.Open, FileAccess.Read, FileShare.Read))
    using (var hive = new RegistryHive(stream))
    {
        var tz = hive.Root.OpenSubKey(@"ControlSet001\Control\TimeZoneInformation");
        var w32 = hive.Root.OpenSubKey(@"ControlSet001\Services\W32Time\Parameters");
        if (tz?.GetValue("TimeZoneKeyName") as string != "AUS Eastern Standard Time"
            || !IsDword(tz.GetValue("Bias"), -600)
            || !IsDword(tz.GetValue("DaylightBias"), -60)
            || tz.GetValue("StandardName") as string != "@tzres.dll,-672"
            || tz.GetValue("DaylightStart") is not byte[] start
            || !start.SequenceEqual(tzi[28..44])
            || hive.Root.OpenSubKey("CurrentControlSet") != null
            || w32?.GetValue("Type") as string != "NoSync")
        {
            Console.Error.WriteLine("time zone self-test failed");
            return 1;
        }
    }
    File.Delete(softPath);
    File.Delete(sysPath);
    Console.WriteLine("hive self-test ok");
    return 0;
}

static string? ReadField(Stream input, out bool eof, out bool truncated)
{
    eof = false;
    truncated = false;
    var bytes = new List<byte>();
    int c = input.ReadByte();
    if (c < 0)
    {
        eof = true;
        return null;
    }
    while (c >= 0 && c != 0)
    {
        bytes.Add((byte)c);
        c = input.ReadByte();
    }
    if (c < 0)
    {
        truncated = true;
    }
    return Encoding.UTF8.GetString(bytes.ToArray());
}
