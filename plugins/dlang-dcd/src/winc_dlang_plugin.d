/// Winc code plugin for D (dlang) — native D2 binary, zero Python dependency.
///
/// Capabilities:
/// - Auto-downloads `dcd-server` / `dcd-client` (with Windows native `_O_BINARY`
///   stdio proxy) and optionally `serve-d` from GitHub Releases into `~/.local/bin`.
/// - Installs/builds `dfmt` and `dscanner` via DUB into `~/.local/bin`.
/// - Auto-configures D/DUB projects by merging `importPaths`, `dscanner`, and `dfmt`
///   into `.winc/config.json` and adding `.winc/` to `.git/info/exclude`.
/// - Watches `dub.json` / `dub.sdl` / `dub.selections.json` in the background and
///   refreshes `.winc/config.json` automatically on changes.
module winc_dlang_plugin;

import core.atomic : atomicLoad, atomicStore;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import std.algorithm : canFind, sort;
import std.array : appender;
import std.conv : to;
import std.datetime.systime : SysTime;
import std.file : SpanMode, dirEntries, exists, getAttributes, getcwd, isDir, isFile, mkdirRecurse,
    read, readText, remove, rmdirRecurse, setAttributes, tempDir, thisExePath, timeLastModified, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName, extension,
    isAbsolute, pathSplitter, stripExtension;
import std.process : Config, ProcessException, Redirect, environment, execute, pipeProcess,
    spawnProcess, wait;
import std.stdio : File, stderr, stdin, stdout;
import std.string : endsWith, indexOf, startsWith, strip, stripLeft, stripRight, toLower, toUpper;
import std.utf : toUTF16z;
import std.zip : ZipArchive;

version (Windows)
{
    pragma(lib, "user32");
    pragma(lib, "advapi32");
    import core.sys.windows.windows : DWORD, GetStdHandle, HANDLE, HKEY, HKEY_CURRENT_USER,
        HWND_BROADCAST, KEY_READ, KEY_WRITE, LRESULT, MoveFileExW, MOVEFILE_REPLACE_EXISTING,
        MOVEFILE_WRITE_THROUGH, REG_EXPAND_SZ, REG_SZ, ReadFile, RegCloseKey, RegOpenKeyExW,
        RegQueryValueExW, RegSetValueExW, SMTO_ABORTIFHUNG, STD_INPUT_HANDLE,
        STD_OUTPUT_HANDLE, SendMessageTimeoutW, WM_SETTINGCHANGE, WriteFile;

    extern (C) int _setmode(int fd, int mode);
    extern (C) int _read(int fd, void* buf, uint count);
    extern (C) int _write(int fd, const void* buf, uint count);
    enum int _O_BINARY = 0x8000;
    enum string EXE_SUFFIX = ".exe";
    enum char PATH_SEP = ';';
}
else
{
    import core.sys.posix.unistd : posixRead = read, posixWrite = write;
    import core.stdc.errno : EINTR, errno;
    enum string EXE_SUFFIX = "";
    enum char PATH_SEP = ':';
}

enum string DCD_RELEASES_API = "https://api.github.com/repos/dlang-community/DCD/releases/latest";
enum string SERVED_RELEASES_API = "https://api.github.com/repos/Pure-D/serve-d/releases/latest";
enum string USER_AGENT = "winc-dlang-dcd/0.5.0";

// ponytail: DCD v0.19.6 (and master) has four Windows LSP bugs:
//   1. jsonrpc.d mixes fgetc() in _O_TEXT mode with stdin.rawRead() which flips
//      fd 0 to _O_BINARY, corrupting framing whenever pipelined messages cross
//      UCRT's 4096-byte FILE* buffer boundary.
//   2. handlers.d's uriToPath("file:///C:/...") strips only "file://", leaving
//      a leading "/C:/..." that makes dscanner pipeProcess fail with ERROR_DIRECTORY.
//   3. pathToUri emits malformed "file://C%3A%5C..." URIs (escaped as \/ by std.json).
//   4. stdlib.d calls searchPathFor("dmd.exe") -> "dmd.exe.exe" and ignores
//      [Environment] in sc.ini, firing a false-positive "could not locate stdlib" popup.
// Winc also looks up plugin LSPs on Windows by exact .exe filename (Shell::find_exact).
// Remove this proxy once upstream DCD fixes all four bugs.
enum string WINDOWS_LSP_PROXY_D = q"PROXY_EOF
module dcd_lsp_proxy;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import std.algorithm : canFind;
import std.conv : to;
import std.file : exists, isDir, isFile, readText, thisExePath;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : Redirect, pipeProcess, spawnProcess, wait;
import std.stdio : stdin, stdout;
import std.string : indexOf, startsWith, strip, stripRight, toLower;

version (Windows)
{
    extern (C) int _setmode(int fd, int mode);
    extern (C) int _read(int fd, void* buf, uint count);
    extern (C) int _write(int fd, const void* buf, uint count);
    enum int _O_BINARY = 0x8000;
}

private bool writeAll(int fd, const(ubyte)[] data)
{
    size_t sent = 0;
    while (sent < data.length)
    {
        auto remaining = data.length - sent;
        uint chunk = remaining > uint.max ? uint.max : cast(uint) remaining;
        int n = _write(fd, data.ptr + sent, chunk);
        if (n <= 0)
            return false;
        sent += cast(size_t) n;
    }
    return true;
}

private bool readExact(int fd, ubyte[] buf)
{
    size_t got = 0;
    while (got < buf.length)
    {
        auto remaining = buf.length - got;
        uint chunk = remaining > uint.max ? uint.max : cast(uint) remaining;
        int n = _read(fd, buf.ptr + got, chunk);
        if (n <= 0)
            return false;
        got += cast(size_t) n;
    }
    return true;
}

private bool readHeader(int fd, out size_t contentLength)
{
    contentLength = 0;
    char[] header;
    ubyte[1] b;
    while (true)
    {
        int n = _read(fd, b.ptr, 1);
        if (n <= 0)
            return false;
        header ~= cast(char) b[0];
        if (header.length >= 4
            && header[$ - 4] == '\r' && header[$ - 3] == '\n'
            && header[$ - 2] == '\r' && header[$ - 1] == '\n')
            break;
        if (header.length > 16 * 1024)
            return false;
    }

    auto text = cast(string) header[0 .. $ - 4];
    bool found = false;
    size_t start = 0;
    while (start <= text.length)
    {
        auto nl = text.indexOf('\n', start);
        auto line = (nl < 0 ? text[start .. $] : text[start .. nl]).stripRight("\r");
        auto colon = line.indexOf(':');
        if (colon >= 0 && line[0 .. colon].strip().toLower() == "content-length")
        {
            try
            {
                auto parsed = line[colon + 1 .. $].strip().to!size_t;
                if (parsed > 64 * 1024 * 1024)
                    return false;
                contentLength = parsed;
                found = true;
            }
            catch (Exception)
            {
                return false;
            }
        }
        if (nl < 0)
            break;
        start = cast(size_t) nl + 1;
    }
    return found;
}

private bool isUnescapedQuote(string s, size_t pos)
{
    size_t bs = 0;
    size_t k = pos;
    while (k > 0 && s[k - 1] == '\\')
    {
        ++bs;
        --k;
    }
    return (bs & 1) == 0;
}

private string fixWindowsFileUris(string jsonText)
{
    string outStr;
    size_t i = 0;
    while (i < jsonText.length)
    {
        auto idx = jsonText.indexOf(`"file:`, i);
        if (idx < 0)
        {
            outStr ~= jsonText[i .. $];
            break;
        }
        size_t pos = cast(size_t) idx;
        if (!isUnescapedQuote(jsonText, pos))
        {
            outStr ~= jsonText[i .. pos + 1];
            i = pos + 1;
            continue;
        }
        size_t after = pos + `"file:`.length;
        // Match both standard `"file://` and std.json-escaped `"file:\/\/`.
        int slashes = 0;
        while (after < jsonText.length && slashes < 2)
        {
            if (jsonText[after] == '/')
            {
                ++after;
                ++slashes;
            }
            else if (after + 1 < jsonText.length && jsonText[after] == '\\' && jsonText[after + 1] == '/')
            {
                after += 2;
                ++slashes;
            }
            else
            {
                break;
            }
        }
        if (slashes != 2 || after + 1 >= jsonText.length)
        {
            outStr ~= jsonText[i .. (after > pos ? after : pos + 1)];
            i = (after > pos ? after : pos + 1);
            continue;
        }
        char drive = jsonText[after];
        bool isDrive = (drive >= 'A' && drive <= 'Z') || (drive >= 'a' && drive <= 'z');
        size_t afterColon = 0;
        if (isDrive)
        {
            if (after + 3 < jsonText.length && jsonText[after + 1] == '%' && jsonText[after + 2] == '3'
                && (jsonText[after + 3] == 'A' || jsonText[after + 3] == 'a'))
                afterColon = after + 4;
            else if (jsonText[after + 1] == ':')
                afterColon = after + 2;
        }
        bool hasSep = false;
        if (afterColon > 0 && afterColon < jsonText.length)
        {
            if (jsonText[afterColon] == '/')
                hasSep = true;
            else if (afterColon + 1 < jsonText.length && jsonText[afterColon] == '\\'
                && (jsonText[afterColon + 1] == '\\' || jsonText[afterColon + 1] == '/'))
                hasSep = true;
            else if (afterColon + 2 < jsonText.length && jsonText[afterColon] == '%' && jsonText[afterColon + 1] == '5'
                && (jsonText[afterColon + 2] == 'C' || jsonText[afterColon + 2] == 'c'))
                hasSep = true;
        }
        if (!hasSep)
        {
            outStr ~= jsonText[i .. after];
            i = after;
            continue;
        }

        outStr ~= jsonText[i .. pos];
        char upperDrive = (drive >= 'a' && drive <= 'z') ? cast(char)(drive - 32) : drive;
        outStr ~= "\"file:///";
        outStr ~= upperDrive;
        outStr ~= ':';

        size_t j = afterColon;
        while (j < jsonText.length)
        {
            char c = jsonText[j];
            if (c == '"')
            {
                outStr ~= '"';
                ++j;
                break;
            }
            if (c == '%' && j + 2 < jsonText.length && jsonText[j + 1] == '5'
                && (jsonText[j + 2] == 'C' || jsonText[j + 2] == 'c'))
            {
                outStr ~= '/';
                j += 3;
            }
            else if (c == '\\' && j + 1 < jsonText.length && (jsonText[j + 1] == '\\' || jsonText[j + 1] == '/'))
            {
                outStr ~= '/';
                j += 2;
            }
            else
            {
                outStr ~= c;
                ++j;
            }
        }
        i = j;
    }
    return outStr;
}

private string toDcdWindowsFileUris(string jsonText)
{
    string outStr;
    size_t i = 0;
    while (i < jsonText.length)
    {
        auto idx = jsonText.indexOf(`"file:`, i);
        if (idx < 0)
        {
            outStr ~= jsonText[i .. $];
            break;
        }
        size_t pos = cast(size_t) idx;
        if (!isUnescapedQuote(jsonText, pos))
        {
            outStr ~= jsonText[i .. pos + 1];
            i = pos + 1;
            continue;
        }
        size_t after = pos + `"file:`.length;
        int slashes = 0;
        while (after < jsonText.length && slashes < 3)
        {
            if (jsonText[after] == '/')
            {
                ++after;
                ++slashes;
            }
            else if (after + 1 < jsonText.length && jsonText[after] == '\\' && jsonText[after + 1] == '/')
            {
                after += 2;
                ++slashes;
            }
            else
            {
                break;
            }
        }
        if (slashes != 3 || after + 1 >= jsonText.length)
        {
            outStr ~= jsonText[i .. (after > pos ? after : pos + 1)];
            i = (after > pos ? after : pos + 1);
            continue;
        }
        char drive = jsonText[after];
        bool isDrive = (drive >= 'A' && drive <= 'Z') || (drive >= 'a' && drive <= 'z');
        size_t afterColon = 0;
        if (isDrive)
        {
            if (after + 3 < jsonText.length && jsonText[after + 1] == '%' && jsonText[after + 2] == '3'
                && (jsonText[after + 3] == 'A' || jsonText[after + 3] == 'a'))
                afterColon = after + 4;
            else if (jsonText[after + 1] == ':')
                afterColon = after + 2;
        }
        size_t afterSep = 0;
        if (afterColon > 0 && afterColon < jsonText.length)
        {
            if (jsonText[afterColon] == '/')
                afterSep = afterColon + 1;
            else if (afterColon + 1 < jsonText.length && jsonText[afterColon] == '\\' && jsonText[afterColon + 1] == '/')
                afterSep = afterColon + 2;
        }
        if (afterSep == 0)
        {
            outStr ~= jsonText[i .. after];
            i = after;
            continue;
        }

        outStr ~= jsonText[i .. pos];
        outStr ~= "\"file://";
        outStr ~= drive;
        outStr ~= ":/";

        size_t j = afterSep;
        while (j < jsonText.length)
        {
            char c = jsonText[j];
            if (c == '\\' && j + 1 < jsonText.length)
            {
                if (jsonText[j + 1] == '/')
                    outStr ~= '/';
                else
                    outStr ~= jsonText[j .. j + 2];
                j += 2;
            }
            else if (c == '"')
            {
                outStr ~= '"';
                ++j;
                break;
            }
            else
            {
                outStr ~= c;
                ++j;
            }
        }
        i = j;
    }
    return outStr;
}

private bool isStdlibMissingPopup(string jsonText)
{
    return (jsonText.canFind(`"window/showMessage"`) || jsonText.canFind(`"window\/showMessage"`))
        && jsonText.canFind("DCD could not locate the D standard library");
}

private string jsonIdKey(JSONValue id)
{
    if (id.type == JSONType.integer)
        return "i:" ~ id.integer.to!string;
    if (id.type == JSONType.uinteger)
        return "i:" ~ id.uinteger.to!string;
    if (id.type == JSONType.string)
        return "s:" ~ id.str;
    return null;
}

int main(string[] args)
{
    auto exeDir = thisExePath().dirName;
    auto realBin = buildPath(exeDir, "dcd-server-bin.exe");
    auto passArgs = args.length > 1 ? args[1 .. $] : [];
    if (!passArgs.canFind("--lsp"))
        return wait(spawnProcess([realBin] ~ passArgs));

    string[] launchArgs = [realBin] ~ passArgs;
    bool hasStdlibFlag = false;
    foreach (a; passArgs)
    {
        if (a == "-I" || a.startsWith("-I"))
        {
            hasStdlibFlag = true;
            break;
        }
    }
    if (!hasStdlibFlag)
    {
        auto stdlibFile = buildPath(exeDir, "dcd-stdlib.txt");
        if (exists(stdlibFile) && isFile(stdlibFile))
        {
            try
            {
                auto txt = readText(stdlibFile);
                size_t start = 0;
                while (start <= txt.length)
                {
                    auto nl = txt.indexOf('\n', start);
                    auto line = (nl < 0 ? txt[start .. $] : txt[start .. nl]).strip();
                    if (line.length && exists(line) && isDir(line))
                    {
                        launchArgs ~= "-I" ~ line;
                        hasStdlibFlag = true;
                    }
                    if (nl < 0)
                        break;
                    start = cast(size_t) nl + 1;
                }
            }
            catch (Exception)
            {}
        }
    }

    _setmode(stdin.fileno, _O_BINARY);
    _setmode(stdout.fileno, _O_BINARY);

    auto pipes = pipeProcess(launchArgs, Redirect.stdin | Redirect.stdout);
    int childIn = pipes.stdin.fileno;
    int childOut = pipes.stdout.fileno;
    _setmode(childIn, _O_BINARY);
    _setmode(childOut, _O_BINARY);

    int hostIn = stdin.fileno;
    int hostOut = stdout.fileno;

    auto mtx = new Mutex();
    auto cond = new Condition(mtx);
    string[] pendingToChild;
    bool hostClosed = false;
    bool childExited = false;
    bool waitingResponse = false;
    string expectedId;
    bool swallowExpected = false;
    bool hasStdlib = hasStdlibFlag;

    bool sendFrameToChild(string bodyText)
    {
        auto buf = cast(ubyte[]) bodyText.dup;
        // RFC 8259 forbids raw \r/\n inside JSON strings, so replacing them
        // with spaces preserves byte length and avoids _O_TEXT shrinkage in DCD.
        foreach (ref c; buf)
        {
            if (c == '\r' || c == '\n')
                c = ' ';
        }
        auto hdr = "Content-Length: " ~ buf.length.to!string ~ "\r\r\n\r\r\n";
        if (!writeAll(childIn, cast(const(ubyte)[]) hdr))
            return false;
        return writeAll(childIn, buf);
    }

    auto childReader = new Thread({
        scope (exit)
        {
            synchronized (mtx)
            {
                childExited = true;
                cond.notifyAll();
            }
        }
        ubyte[] outBuf;
        while (true)
        {
            size_t len;
            if (!readHeader(childOut, len))
                break;
            if (outBuf.length < len)
                outBuf.length = len;
            auto slice = outBuf[0 .. len];
            if (!readExact(childOut, slice))
                break;
            auto rawJson = (cast(string) slice).idup;

            string respId;
            bool isResponse = false;
            try
            {
                auto parsed = parseJSON(rawJson);
                if (parsed.type == JSONType.object && "id" in parsed && "method" !in parsed)
                {
                    respId = jsonIdKey(parsed["id"]);
                    isResponse = respId.length > 0;
                }
            }
            catch (Exception)
            {}

            bool drop = false;
            bool suppressStdlib = false;
            synchronized (mtx)
            {
                if (isResponse && waitingResponse && respId == expectedId)
                {
                    drop = swallowExpected;
                    waitingResponse = false;
                    expectedId = null;
                    swallowExpected = false;
                    cond.notifyAll();
                }
                suppressStdlib = hasStdlib;
            }
            if (drop)
                continue;
            if (suppressStdlib && isStdlibMissingPopup(rawJson))
                continue;

            auto fixed = fixWindowsFileUris(rawJson);
            auto hdr = "Content-Length: " ~ fixed.length.to!string ~ "\r\n\r\n";
            if (!writeAll(hostOut, cast(const(ubyte)[]) hdr))
                break;
            if (!writeAll(hostOut, cast(const(ubyte)[]) fixed))
                break;
        }
    });
    childReader.start();

    auto hostReader = new Thread({
        scope (exit)
        {
            synchronized (mtx)
            {
                hostClosed = true;
                cond.notifyAll();
            }
        }
        ubyte[] bodyBuf;
        while (true)
        {
            size_t len;
            if (!readHeader(hostIn, len))
                break;
            if (bodyBuf.length < len)
                bodyBuf.length = len;
            auto slice = bodyBuf[0 .. len];
            if (!readExact(hostIn, slice))
                break;
            auto rawMsg = cast(string) slice.idup;
            synchronized (mtx)
            {
                pendingToChild ~= rawMsg;
                cond.notifyAll();
            }
        }
    });
    hostReader.isDaemon = true;
    hostReader.start();

    ulong syncSeq = 0;
    while (true)
    {
        string rawMsg;
        synchronized (mtx)
        {
            while (pendingToChild.length == 0 && !hostClosed && !childExited)
                cond.wait();
            if (childExited || (pendingToChild.length == 0 && hostClosed))
                break;
            rawMsg = pendingToChild[0];
            pendingToChild = pendingToChild[1 .. $];
        }

        bool isClientRequest = false;
        string reqKey;
        bool isExit = false;
        try
        {
            auto j = parseJSON(rawMsg);
            if (j.type == JSONType.object && "method" in j && j["method"].type == JSONType.string)
            {
                auto method = j["method"].str;
                if (method == "exit")
                    isExit = true;
                if ("id" in j)
                {
                    reqKey = jsonIdKey(j["id"]);
                    isClientRequest = reqKey.length > 0;
                }
                if (method == "initialize" && "params" in j && j["params"].type == JSONType.object)
                {
                    auto params = j["params"];
                    if ("initializationOptions" in params && params["initializationOptions"].type == JSONType.object)
                    {
                        auto opts = params["initializationOptions"];
                        if ("importPaths" in opts && opts["importPaths"].type == JSONType.array && opts["importPaths"].array.length > 0)
                        {
                            synchronized (mtx)
                                hasStdlib = true;
                        }
                    }
                }
            }
        }
        catch (Exception)
        {}

        auto wireMsg = toDcdWindowsFileUris(rawMsg);
        if (isClientRequest)
        {
            synchronized (mtx)
            {
                if (childExited)
                    break;
                waitingResponse = true;
                expectedId = reqKey;
                swallowExpected = false;
            }
            if (!sendFrameToChild(wireMsg))
                break;
            synchronized (mtx)
            {
                while (waitingResponse && !childExited)
                    cond.wait();
            }
        }
        else if (isExit)
        {
            sendFrameToChild(wireMsg);
            break;
        }
        else
        {
            if (!sendFrameToChild(wireMsg))
                break;
            // Let dcd-server-bin.exe finish draining this pipe write in rawRead
            // and restore _O_TEXT with an empty FILE* buffer before the next frame.
            Thread.sleep(dur!"msecs"(15));
            string syncId;
            synchronized (mtx)
            {
                if (childExited)
                    break;
                ++syncSeq;
                syncId = "__winc_sync_" ~ syncSeq.to!string;
                waitingResponse = true;
                expectedId = "s:" ~ syncId;
                swallowExpected = true;
            }
            auto ping = `{"jsonrpc":"2.0","id":"` ~ syncId ~ `","method":"$/wincSync"}`;
            if (!sendFrameToChild(ping))
                break;
            synchronized (mtx)
            {
                while (waitingResponse && !childExited)
                    cond.wait();
            }
        }
    }

    try
        pipes.stdin.close();
    catch (Exception)
    {}

    int rc = wait(pipes.pid);
    childReader.join();
    return rc;
}
PROXY_EOF";

// ---------------------------------------------------------------------------
// Low-level filesystem, PATH, process, and binary stdio helpers
// ---------------------------------------------------------------------------

private string homeDir()
{
    version (Windows)
    {
        auto u = environment.get("USERPROFILE", "");
        if (u.length)
            return u;
        auto drive = environment.get("HOMEDRIVE", "");
        auto path = environment.get("HOMEPATH", "");
        if (drive.length || path.length)
            return drive ~ path;
    }
    return environment.get("HOME", ".");
}

private string defaultBinDir()
{
    return buildNormalizedPath(buildPath(homeDir(), ".local", "bin"));
}

private string normKey(string path)
{
    auto p = buildNormalizedPath(path);
    while (p.length > 1 && (p[$ - 1] == '\\' || p[$ - 1] == '/'))
    {
        version (Windows)
        {
            if (p.length == 3 && p[1] == ':' && (p[2] == '\\' || p[2] == '/'))
                break;
        }
        p = p[0 .. $ - 1];
    }
    version (Windows)
        return p.toLower();
    else
        return p;
}

private string normEnvPathEntry(string raw)
{
    auto s = raw.strip();
    if (s.length >= 2 && s[0] == '"' && s[$ - 1] == '"')
        s = s[1 .. $ - 1];
    if (!s.length)
        return "";
    return normKey(s);
}

private bool isPathSlash(char c)
{
    return c == '/' || c == '\\';
}

private bool isWindowsDeviceOrNtPath(string raw)
{
    auto p = raw.stripLeft();
    if (p.length >= 3 && isPathSlash(p[0]) && p[1] == '?' && p[2] == '?'
        && (p.length == 3 || isPathSlash(p[3])))
        return true;
    if (p.length >= 3 && isPathSlash(p[0]) && isPathSlash(p[1]) && (p[2] == '?' || p[2] == '.')
        && (p.length == 3 || isPathSlash(p[3])))
        return true;
    return false;
}

private bool isWindowsNetworkOrDevicePath(string raw)
{
    auto p = raw.stripLeft();
    if (isWindowsDeviceOrNtPath(p))
        return true;
    return p.length >= 2 && isPathSlash(p[0]) && isPathSlash(p[1]);
}

private string normalizeUncLexical(string path)
{
    auto rest = path[2 .. $];
    string[] parts;
    size_t i = 0;
    while (i < rest.length)
    {
        while (i < rest.length && isPathSlash(rest[i]))
            ++i;
        if (i >= rest.length)
            break;
        size_t start = i;
        while (i < rest.length && !isPathSlash(rest[i]))
            ++i;
        auto seg = rest[start .. i];
        if (seg == ".")
            continue;
        if (seg == "..")
        {
            if (parts.length > 2)
                parts = parts[0 .. $ - 1];
            continue;
        }
        parts ~= seg;
    }
    if (!parts.length)
        return `\\`;
    return `\\` ~ joinStrings(parts, `\`);
}

private string canonicalComparePath(string path)
{
    if (!path.length)
        return "";
    // Check UNC prefix before buildNormalizedPath (POSIX collapses leading // to /).
    bool isWinUnc = path.length >= 2 && isPathSlash(path[0]) && isPathSlash(path[1]);
    if (isWinUnc)
        return normalizeUncLexical(path).toLower();

    auto p = buildNormalizedPath(path);
    version (Windows)
    {
        p = replaceAllStr(p, "/", `\`);
        while (p.length > 1 && p[$ - 1] == '\\')
        {
            if (p.length == 3 && p[1] == ':' && p[2] == '\\')
                break;
            p = p[0 .. $ - 1];
        }
        return p.toLower();
    }
    else
    {
        while (p.length > 1 && p[$ - 1] == '/')
            p = p[0 .. $ - 1];
        return p;
    }
}

private bool isPathWithinRoot(string candidate, string root)
{
    auto c = canonicalComparePath(candidate);
    auto r = canonicalComparePath(root);
    if (!c.length || !r.length)
        return false;
    if (c == r)
        return true;
    if (!c.startsWith(r))
        return false;
    return isPathSlash(r[$ - 1]) || (c.length > r.length && isPathSlash(c[r.length]));
}

private bool isPathWithinAnyRoot(string candidate, string[] roots)
{
    foreach (r; roots)
    {
        if (isPathWithinRoot(candidate, r))
            return true;
    }
    return false;
}

private bool isSafeDubPathSegment(string seg)
{
    if (!seg.length || seg == "." || seg == "..")
        return false;
    foreach (char c; seg)
    {
        if (c == '/' || c == '\\' || c == ':' || c == '?' || c == '*' || cast(ubyte) c < 0x20)
            return false;
    }
    return true;
}

private string resolveSafeManifestPath(string baseDir, string rawPath, string[] allowedRoots)
{
    auto trimmed = rawPath.strip();
    if (!trimmed.length || trimmed.canFind('\0'))
        return null;
    if (isWindowsDeviceOrNtPath(trimmed))
        return null;

    bool rawIsNet = isWindowsNetworkOrDevicePath(trimmed);
    string resolved;
    if (rawIsNet)
    {
        resolved = normalizeUncLexical(trimmed);
    }
    else
    {
        auto joined = buildPath(baseDir, trimmed);
        if (isWindowsNetworkOrDevicePath(joined))
            resolved = normalizeUncLexical(joined);
        else
            resolved = buildNormalizedPath(joined.absolutePath());
    }

    if (!resolved.length || isWindowsDeviceOrNtPath(resolved))
        return null;
    if (rawIsNet || isWindowsNetworkOrDevicePath(resolved))
        return isPathWithinAnyRoot(resolved, allowedRoots) ? resolved : null;
    return resolved;
}

private bool isSafeRelativeProjectSubpath(string projectRoot, string rawSubpath)
{
    auto trimmed = rawSubpath.strip();
    if (!trimmed.length)
        return true;
    if (trimmed.canFind('\0') || isWindowsNetworkOrDevicePath(trimmed))
        return false;
    if (isAbsolute(trimmed) || isPathSlash(trimmed[0]))
        return false;
    if (trimmed.length >= 2 && trimmed[1] == ':'
        && ((trimmed[0] >= 'A' && trimmed[0] <= 'Z') || (trimmed[0] >= 'a' && trimmed[0] <= 'z')))
        return false;
    auto resolved = resolveSafeManifestPath(projectRoot, trimmed, [projectRoot]);
    return resolved.length > 0 && isPathWithinRoot(resolved, projectRoot);
}

private string makeTempDir(string prefix)
{
    import std.uuid : randomUUID;
    auto dir = buildPath(tempDir(), prefix ~ randomUUID().toString());
    mkdirRecurse(dir);
    return dir;
}

private void removeQuiet(string path) nothrow
{
    try
    {
        if (exists(path))
            remove(path);
    }
    catch (Exception)
    {}
}

private void rmdirQuiet(string path) nothrow
{
    try
    {
        if (exists(path))
            rmdirRecurse(path);
    }
    catch (Exception)
    {}
}

private void writeAtomic(string dest, const(ubyte)[] data, bool executable = false)
{
    import std.uuid : randomUUID;
    auto parent = dest.dirName;
    if (!exists(parent))
        mkdirRecurse(parent);
    auto tmp = buildPath(parent, "." ~ dest.baseName ~ "." ~ randomUUID().toString() ~ ".tmp");
    bool moved = false;
    scope (exit)
    {
        if (!moved)
            removeQuiet(tmp);
    }
    write(tmp, data);
    version (Posix)
    {
        import std.conv : octal;
        if (executable)
            setAttributes(tmp, getAttributes(tmp) | octal!755);
    }
    version (Windows)
    {
        if (!MoveFileExW(tmp.toUTF16z, dest.toUTF16z, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            throw new Exception("MoveFileExW failed moving " ~ tmp ~ " to " ~ dest);
        moved = true;
    }
    else
    {
        import std.file : rename;
        rename(tmp, dest);
        moved = true;
    }
}

private string whichExe(string name)
{
    if (!name.length)
        return null;
    string[] candidates;
    version (Windows)
    {
        if (name.extension.length)
            candidates = [name];
        else
        {
            candidates = [name ~ ".exe", name ~ ".cmd", name ~ ".bat", name];
        }
    }
    else
    {
        candidates = [name];
    }

    auto pathEnv = environment.get("PATH", "");
    size_t start = 0;
    while (start <= pathEnv.length)
    {
        auto sep = pathEnv.indexOf(PATH_SEP, start);
        auto dir = (sep < 0 ? pathEnv[start .. $] : pathEnv[start .. sep]).strip();
        if (dir.length >= 2 && dir[0] == '"' && dir[$ - 1] == '"')
            dir = dir[1 .. $ - 1];
        if (dir.length)
        {
            foreach (cand; candidates)
            {
                auto full = buildPath(dir, cand);
                if (exists(full) && isFile(full))
                    return buildNormalizedPath(full);
            }
        }
        if (sep < 0)
            break;
        start = cast(size_t) sep + 1;
    }
    return null;
}

private bool ensureBinDirOnUserPath(string binDir)
{
    auto target = normEnvPathEntry(binDir);
    auto curPath = environment.get("PATH", "");
    bool inProc = false;
    {
        size_t start = 0;
        while (start <= curPath.length)
        {
            auto sep = curPath.indexOf(PATH_SEP, start);
            auto part = sep < 0 ? curPath[start .. $] : curPath[start .. sep];
            if (normEnvPathEntry(part) == target)
            {
                inProc = true;
                break;
            }
            if (sep < 0)
                break;
            start = cast(size_t) sep + 1;
        }
    }
    if (!inProc)
        environment["PATH"] = curPath.length ? (binDir ~ PATH_SEP ~ curPath) : binDir;

    version (Windows)
    {
        try
        {
            HKEY key;
            auto subKey = "Environment"w.ptr;
            if (RegOpenKeyExW(HKEY_CURRENT_USER, subKey, 0, KEY_READ | KEY_WRITE, &key) != 0)
                return false;
            scope (exit)
                RegCloseKey(key);

            auto valueName = "Path"w.ptr;
            DWORD regType = 0;
            DWORD sizeBytes = 0;
            wstring existing;
            auto qrc = RegQueryValueExW(key, valueName, null, &regType, null, &sizeBytes);
            if (qrc == 0 && sizeBytes >= wchar.sizeof)
            {
                auto buf = new wchar[(sizeBytes / wchar.sizeof) + 1];
                DWORD actual = sizeBytes;
                if (RegQueryValueExW(key, valueName, null, &regType, cast(ubyte*) buf.ptr, &actual) == 0)
                {
                    size_t n = actual / wchar.sizeof;
                    while (n > 0 && buf[n - 1] == 0)
                        --n;
                    existing = buf[0 .. n].idup;
                }
            }
            else
            {
                regType = REG_EXPAND_SZ;
            }

            import std.conv : to;
            auto existingUtf8 = existing.to!string;
            auto parts = appender!(string[])();
            size_t start = 0;
            bool already = false;
            while (start <= existingUtf8.length)
            {
                auto sep = existingUtf8.indexOf(';', start);
                auto p = (sep < 0 ? existingUtf8[start .. $] : existingUtf8[start .. sep]).strip();
                if (p.length)
                {
                    if (normEnvPathEntry(p) == target)
                        already = true;
                    parts.put(p);
                }
                if (sep < 0)
                    break;
                start = cast(size_t) sep + 1;
            }
            if (already)
                return false;
            parts.put(binDir);

            string joined;
            foreach (i, p; parts.data)
            {
                if (i > 0)
                    joined ~= ';';
                joined ~= p;
            }
            auto joinedW = joined.to!wstring ~ '\0';
            DWORD newType = (regType == REG_SZ || regType == REG_EXPAND_SZ) ? regType : REG_EXPAND_SZ;
            if (RegSetValueExW(
                key,
                valueName,
                0,
                newType,
                cast(const(ubyte)*) joinedW.ptr,
                cast(DWORD)(joinedW.length * wchar.sizeof)) != 0)
                return false;

            DWORD res = 0;
            SendMessageTimeoutW(
                HWND_BROADCAST,
                WM_SETTINGCHANGE,
                0,
                cast(LRESULT) cast(size_t) "Environment"w.ptr,
                SMTO_ABORTIFHUNG,
                2000,
                &res);
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }
    else
    {
        return false;
    }
}

private string curlExe()
{
    version (Windows)
    {
        auto cw = whichExe("curl.exe");
        if (cw.length)
            return cw;
        auto sys = buildPath(environment.get("SystemRoot", `C:\Windows`), "System32", "curl.exe");
        if (exists(sys) && isFile(sys))
            return sys;
    }
    auto c = whichExe("curl");
    if (c.length)
        return c;
    throw new Exception("curl was not found on PATH.");
}

private string httpGetText(string url)
{
    auto res = execute([
        curlExe(), "-fsSL",
        "-H", "User-Agent: " ~ USER_AGENT,
        "--connect-timeout", "20",
        "--max-time", "30",
        url,
    ]);
    if (res.status != 0)
        throw new Exception("HTTP request failed for " ~ url ~ ": " ~ res.output.strip());
    return res.output;
}

private void httpDownloadFile(string url, string dest)
{
    auto res = execute([
        curlExe(), "-fsSL",
        "-H", "User-Agent: " ~ USER_AGENT,
        "--connect-timeout", "20",
        "--max-time", "120",
        "-o", dest,
        url,
    ]);
    if (res.status != 0 || !exists(dest))
        throw new Exception("Download failed for " ~ url ~ ": " ~ res.output.strip());
}

// ---------------------------------------------------------------------------
// Release asset selection & installers (DCD, serve-d, dfmt, dscanner)
// ---------------------------------------------------------------------------

private string hostOsName()
{
    version (Windows)
        return "windows";
    else version (OSX)
        return "darwin";
    else
        return "linux";
}

private string hostArchName()
{
    version (X86_64)
        return "x86_64";
    else version (AArch64)
        return "aarch64";
    else
        return "unknown";
}

private JSONValue selectReleaseAsset(JSONValue assets, string osName, string archName, string repoKind)
{
    if (assets.type != JSONType.array)
        return JSONValue(null);

    auto os = osName.toLower();
    auto arch = archName.toLower();
    if (arch == "arm64" || arch == "aarch64")
        arch = "aarch64";
    else if (arch == "x86_64" || arch == "amd64" || arch == "x64")
        arch = "x86_64";
    else
        return JSONValue(null);

    string suffix;
    if (repoKind == "dcd")
    {
        if (os == "windows")
        {
            // Upstream DCD does not ship windows-arm64 archives yet; x86_64 runs under Windows 11 Prism emulation.
            if (arch != "x86_64" && arch != "aarch64")
                return JSONValue(null);
            suffix = "-windows-x86_64.zip";
        }
        else if (os == "darwin" || os == "osx" || os == "macos")
            suffix = "-osx-" ~ arch ~ ".tar.gz";
        else if (os == "linux")
            suffix = "-linux-" ~ arch ~ ".tar.gz";
        else
            return JSONValue(null);
    }
    else if (repoKind == "serve-d")
    {
        if (os == "windows")
        {
            if (arch != "x86_64" && arch != "aarch64")
                return JSONValue(null);
            suffix = "-windows-x86_64.zip";
        }
        else if (os == "darwin" || os == "osx" || os == "macos")
            suffix = arch == "aarch64" ? "-osx-arm64.tar.gz" : "-osx-x86_64.tar.gz";
        else if (os == "linux" && arch == "x86_64")
            suffix = "-linux-x86_64.tar.gz";
        else
            return JSONValue(null);
    }
    else
    {
        return JSONValue(null);
    }

    foreach (item; assets.array)
    {
        if (item.type != JSONType.object || "name" !in item || item["name"].type != JSONType.string)
            continue;
        if (item["name"].str.endsWith(suffix))
            return item;
    }
    return JSONValue(null);
}

private string[] extractArchiveBinaries(string archivePath, string binDir, string[string] nameMap)
{
    string[] extracted;
    if (!exists(binDir))
        mkdirRecurse(binDir);

    if (archivePath.toLower().endsWith(".zip"))
    {
        auto raw = cast(ubyte[]) read(archivePath);
        auto za = new ZipArchive(raw);
        foreach (memberName, member; za.directory)
        {
            auto base = baseName(memberName);
            if (auto destName = base in nameMap)
            {
                auto bytes = za.expand(member);
                auto dest = buildPath(binDir, *destName);
                writeAtomic(dest, bytes, true);
                extracted ~= dest;
            }
        }
    }
    else if (archivePath.toLower().endsWith(".tar.gz"))
    {
        auto tmp = makeTempDir("winc-dlang-extract-");
        scope (exit)
            rmdirQuiet(tmp);
        auto res = execute(["tar", "-xzf", archivePath, "-C", tmp]);
        if (res.status != 0)
            throw new Exception("Failed to extract " ~ archivePath ~ ": " ~ res.output.strip());
        foreach (entry; dirEntries(tmp, SpanMode.depth))
        {
            if (!entry.isFile)
                continue;
            auto base = baseName(entry.name);
            if (auto destName = base in nameMap)
            {
                auto dest = buildPath(binDir, *destName);
                writeAtomic(dest, cast(ubyte[]) read(entry.name), true);
                extracted ~= dest;
            }
        }
    }
    else
    {
        throw new Exception("Unsupported archive format: " ~ archivePath);
    }
    return extracted;
}

private string findDcdServer()
{
    auto binDir = defaultBinDir();
    version (Windows)
    {
        auto proxyExe = buildPath(binDir, "dcd-server.exe");
        auto realBin = buildPath(binDir, "dcd-server-bin.exe");
        if (exists(proxyExe) && isFile(proxyExe) && exists(realBin) && isFile(realBin))
            return proxyExe;
        auto found = whichExe("dcd-server");
        if (found.length && normKey(found) != normKey(proxyExe))
            return found;
        return null;
    }
    else
    {
        auto found = whichExe("dcd-server");
        if (found.length)
            return found;
        auto cand = buildPath(binDir, "dcd-server");
        return (exists(cand) && isFile(cand)) ? cand : null;
    }
}

private string findDCompiler()
{
    auto dmd = whichExe("dmd");
    if (dmd.length)
        return dmd;
    auto ldc = whichExe("ldc2");
    if (ldc.length)
        return ldc;
    return null;
}

private string compileWindowsProxy(string binDir)
{
    auto compiler = findDCompiler();
    if (!compiler.length)
        throw new Exception("Neither dmd nor ldc2 found on PATH; cannot compile native Windows dcd-server.exe proxy.");
    auto tmp = makeTempDir("winc-dcd-proxy-");
    scope (exit)
        rmdirQuiet(tmp);
    auto src = buildPath(tmp, "dcd_lsp_proxy.d");
    auto outExe = buildPath(tmp, "dcd-server.exe");
    write(src, WINDOWS_LSP_PROXY_D);
    auto res = execute([compiler, "-O", "-od=" ~ tmp, "-of=" ~ outExe, src], null, Config.none, size_t.max, tmp);
    if (res.status != 0 || !exists(outExe))
        throw new Exception("Failed to compile Windows DCD proxy with " ~ compiler ~ ": " ~ res.output.strip());
    auto dest = buildPath(binDir, "dcd-server.exe");
    writeAtomic(dest, cast(ubyte[]) read(outExe), true);
    return dest;
}

private auto runCapture(const(char[])[] args, string workDir = null)
{
    import std.process : pipe;
    import std.typecons : Tuple;
    version (Windows)
        enum string nullPath = "NUL";
    else
        enum string nullPath = "/dev/null";

    auto nulIn = File(nullPath, "rb");
    scope (exit)
        nulIn.close();
    auto outPipe = pipe();
    auto pid = spawnProcess(
        args,
        nulIn,
        outPipe.writeEnd,
        outPipe.writeEnd,
        null,
        Config.none,
        workDir);
    outPipe.writeEnd.close();

    auto buf = appender!(char[])();
    ubyte[8192] chunk;
    while (true)
    {
        auto slice = outPipe.readEnd.rawRead(chunk);
        if (!slice.length)
            break;
        buf.put(cast(const(char)[]) slice);
    }
    outPipe.readEnd.close();
    int rc = wait(pid);
    return Tuple!(int, "status", string, "output")(rc, buf.data.idup);
}

private string firstOutputLine(string text)
{
    auto t = text.strip();
    auto nl = t.indexOf('\n');
    return (nl < 0 ? t : t[0 .. nl]).stripRight("\r");
}

private bool writeStdlibConf(string binDir)
{
    auto stdlibPaths = detectStdlibImportPaths();
    if (!stdlibPaths.length)
        return false;
    if (!exists(binDir))
        mkdirRecurse(binDir);
    auto confPath = buildPath(binDir, "dcd-stdlib.txt");
    auto content = joinStrings(stdlibPaths, "\n") ~ "\n";
    writeAtomic(confPath, cast(const(ubyte)[]) content, false);
    return true;
}

private bool installDcd(bool force, void function(string) log, out string serverPath)
{
    auto existing = findDcdServer();
    if (existing.length && !force)
    {
        auto binDir = existing.dirName;
        cast(void) ensureBinDirOnUserPath(binDir);
        version (Windows)
        {
            auto proxyDest = buildPath(defaultBinDir(), "dcd-server.exe");
            auto realBin = buildPath(defaultBinDir(), "dcd-server-bin.exe");
            if (normKey(existing) == normKey(proxyDest) && exists(realBin) && isFile(realBin))
            {
                try
                {
                    if (timeLastModified(thisExePath()) > timeLastModified(existing))
                        cast(void) compileWindowsProxy(defaultBinDir());
                }
                catch (Exception)
                {}
            }
            try
                cast(void) writeStdlibConf(defaultBinDir());
            catch (Exception)
            {}
        }
        serverPath = existing;
        return false;
    }

    log("Fetching latest DCD release metadata from GitHub...");
    auto rel = parseJSON(httpGetText(DCD_RELEASES_API));
    auto tag = ("tag_name" in rel && rel["tag_name"].type == JSONType.string) ? rel["tag_name"].str : "unknown";
    auto asset = selectReleaseAsset("assets" in rel ? rel["assets"] : JSONValue(null), hostOsName(), hostArchName(), "dcd");
    if (asset.type != JSONType.object)
        throw new Exception("No DCD release asset found for " ~ hostOsName() ~ " " ~ hostArchName() ~ " (" ~ tag ~ ")");

    auto name = asset["name"].str;
    auto url = asset["browser_download_url"].str;
    log("Downloading " ~ name ~ " (" ~ tag ~ ")...");

    auto tmp = makeTempDir("winc-dcd-dl-");
    scope (exit)
        rmdirQuiet(tmp);
    auto archive = buildPath(tmp, name);
    httpDownloadFile(url, archive);

    auto binDir = defaultBinDir();
    string[string] nameMap;
    version (Windows)
    {
        nameMap["dcd-server.exe"] = "dcd-server-bin.exe";
        nameMap["dcd-client.exe"] = "dcd-client.exe";
    }
    else
    {
        nameMap["dcd-server"] = "dcd-server";
        nameMap["dcd-client"] = "dcd-client";
    }
    cast(void) extractArchiveBinaries(archive, binDir, nameMap);

    version (Windows)
    {
        auto realServer = buildPath(binDir, "dcd-server-bin.exe");
        if (!exists(realServer))
            throw new Exception("Archive " ~ name ~ " did not contain dcd-server.exe");
        serverPath = compileWindowsProxy(binDir);
        foreach (staleName; ["dcd-server.cmd", "dcd-lsp-proxy.py"])
        {
            auto stale = buildPath(binDir, staleName);
            if (exists(stale))
                remove(stale);
        }
        cast(void) writeStdlibConf(binDir);
    }
    else
    {
        serverPath = buildPath(binDir, "dcd-server");
        if (!exists(serverPath))
            throw new Exception("Archive " ~ name ~ " did not contain dcd-server");
    }

    if (ensureBinDirOnUserPath(binDir))
        log("Added " ~ binDir ~ " to user PATH.");

    auto ver = execute([serverPath, "--version"]);
    if (ver.status != 0)
        throw new Exception("dcd-server --version failed: " ~ ver.output.strip());
    log("Installed DCD " ~ tag ~ " to " ~ binDir ~ " (" ~ firstOutputLine(ver.output) ~ ")");
    return true;
}

private bool installServeD(bool force, void function(string) log, out string serverPath)
{
    auto binDir = defaultBinDir();
    auto existing = whichExe("serve-d");
    if (!existing.length)
    {
        auto localCand = buildPath(binDir, "serve-d" ~ EXE_SUFFIX);
        if (exists(localCand) && isFile(localCand))
            existing = localCand;
    }
    if (existing.length && !force)
    {
        cast(void) ensureBinDirOnUserPath(existing.dirName);
        serverPath = existing;
        return false;
    }

    log("Fetching latest serve-d release metadata from GitHub...");
    auto rel = parseJSON(httpGetText(SERVED_RELEASES_API));
    auto tag = ("tag_name" in rel && rel["tag_name"].type == JSONType.string) ? rel["tag_name"].str : "unknown";
    auto asset = selectReleaseAsset("assets" in rel ? rel["assets"] : JSONValue(null), hostOsName(), hostArchName(), "serve-d");
    if (asset.type != JSONType.object)
        throw new Exception("No serve-d release asset found for " ~ hostOsName() ~ " " ~ hostArchName() ~ " (" ~ tag ~ ")");

    auto name = asset["name"].str;
    auto url = asset["browser_download_url"].str;
    log("Downloading " ~ name ~ " (" ~ tag ~ ")...");

    auto tmp = makeTempDir("winc-served-dl-");
    scope (exit)
        rmdirQuiet(tmp);
    auto archive = buildPath(tmp, name);
    httpDownloadFile(url, archive);

    string[string] nameMap;
    nameMap["serve-d" ~ EXE_SUFFIX] = "serve-d" ~ EXE_SUFFIX;
    cast(void) extractArchiveBinaries(archive, binDir, nameMap);

    serverPath = buildPath(binDir, "serve-d" ~ EXE_SUFFIX);
    if (!exists(serverPath))
        throw new Exception("Archive " ~ name ~ " did not contain serve-d" ~ EXE_SUFFIX);

    if (ensureBinDirOnUserPath(binDir))
        log("Added " ~ binDir ~ " to user PATH.");

    auto ver = execute([serverPath, "--version"]);
    if (ver.status != 0)
        throw new Exception("serve-d --version failed: " ~ ver.output.strip());
    log("Installed serve-d " ~ tag ~ " to " ~ binDir ~ " (" ~ firstOutputLine(ver.output) ~ ")");
    return true;
}

private string[] dubCacheRootCandidates()
{
    string[] roots;
    string[] candidates;
    auto dubHome = environment.get("DUB_HOME", "").strip();
    if (dubHome.length)
        candidates ~= buildPath(dubHome, "packages");
    version (Windows)
    {
        auto localApp = environment.get("LOCALAPPDATA", "");
        if (localApp.length)
            candidates ~= buildPath(localApp, "dub", "packages");
    }
    candidates ~= buildPath(homeDir(), ".dub", "packages");
    bool[string] seen;
    foreach (c; candidates)
    {
        auto norm = buildNormalizedPath(c);
        auto k = normKey(norm);
        if (k !in seen)
        {
            seen[k] = true;
            roots ~= norm;
        }
    }
    return roots;
}

private string[] dubCacheRoots()
{
    string[] roots;
    foreach (c; dubCacheRootCandidates())
    {
        if (exists(c) && isDir(c))
            roots ~= c;
    }
    return roots;
}

private string findCachedDubPackageDir(string name)
{
    foreach (cache; dubCacheRoots())
    {
        auto pkgRoot = buildPath(cache, name);
        if (!exists(pkgRoot) || !isDir(pkgRoot))
            continue;
        string[] verDirs;
        foreach (e; dirEntries(pkgRoot, SpanMode.shallow))
        {
            if (e.isDir)
                verDirs ~= e.name;
        }
        verDirs.sort!"a > b";
        foreach (vd; verDirs)
        {
            auto nested = buildPath(vd, name);
            if (exists(nested) && isDir(nested) && (exists(buildPath(nested, "dub.json")) || exists(buildPath(nested, "dub.sdl"))))
                return nested;
            if (exists(buildPath(vd, "dub.json")) || exists(buildPath(vd, "dub.sdl")))
                return vd;
        }
    }
    return null;
}

private string findToolBinaryInPackage(string pkgDir, string name)
{
    auto exe = name ~ EXE_SUFFIX;
    foreach (cand; [buildPath(pkgDir, "bin", exe), buildPath(pkgDir, exe)])
    {
        if (exists(cand) && isFile(cand))
            return buildNormalizedPath(cand);
    }
    return null;
}

private string findOptionalTool(string name)
{
    auto w = whichExe(name);
    if (w.length)
        return w;
    auto binCand = buildPath(defaultBinDir(), name ~ EXE_SUFFIX);
    if (exists(binCand) && isFile(binCand))
        return binCand;
    foreach (cache; dubCacheRoots())
    {
        auto pkgRoot = buildPath(cache, name);
        if (!exists(pkgRoot) || !isDir(pkgRoot))
            continue;
        string[] verDirs;
        foreach (e; dirEntries(pkgRoot, SpanMode.shallow))
        {
            if (e.isDir)
                verDirs ~= e.name;
        }
        verDirs.sort!"a > b";
        foreach (vd; verDirs)
        {
            foreach (cand; [
                buildPath(vd, name, "bin", name ~ EXE_SUFFIX),
                buildPath(vd, name, name ~ EXE_SUFFIX),
                buildPath(vd, "bin", name ~ EXE_SUFFIX),
                buildPath(vd, name ~ EXE_SUFFIX),
            ])
            {
                if (exists(cand) && isFile(cand))
                    return buildNormalizedPath(cand);
            }
        }
    }
    return null;
}

private string installTools(bool force, void function(string) log, string preferredCompiler = "")
{
    auto binDir = defaultBinDir();
    if (!exists(binDir))
        mkdirRecurse(binDir);
    auto dubExe = whichExe("dub");
    auto pref = preferredCompiler.strip();
    string buildCompiler;
    if (pref.length && whichExe(pref).length)
        buildCompiler = pref;
    else if (whichExe("dmd").length)
        buildCompiler = "dmd";
    else if (whichExe("ldc2").length)
        buildCompiler = "ldc2";
    string[] installed;

    foreach (name; ["dfmt", "dscanner"])
    {
        auto dest = buildPath(binDir, name ~ EXE_SUFFIX);
        if (!force && exists(dest) && isFile(dest))
        {
            log(name ~ " already installed at " ~ dest);
            installed ~= name;
            continue;
        }

        auto pkgDir = findCachedDubPackageDir(name);
        string builtExe = pkgDir.length ? findToolBinaryInPackage(pkgDir, name) : null;

        if (builtExe.length && !force)
        {
            log("Copying cached " ~ name ~ " from " ~ builtExe ~ "...");
            writeAtomic(dest, cast(ubyte[]) read(builtExe), true);
            installed ~= name;
            continue;
        }

        if (!dubExe.length)
            throw new Exception("dub not found on PATH; cannot install " ~ name);

        if (!pkgDir.length || force)
        {
            log("Fetching " ~ name ~ " via dub...");
            auto fetchRes = execute([dubExe, "fetch", name]);
            if (fetchRes.status != 0 && !pkgDir.length)
                throw new Exception("dub fetch " ~ name ~ " failed: " ~ fetchRes.output.strip());
            pkgDir = findCachedDubPackageDir(name);
            if (!pkgDir.length)
                throw new Exception("Could not locate fetched DUB package directory for " ~ name);
        }

        // Re-check if the package came prebuilt, otherwise build with the available compiler.
        builtExe = findToolBinaryInPackage(pkgDir, name);
        if (!builtExe.length || force)
        {
            if (!buildCompiler.length)
                throw new Exception("Neither dmd nor ldc2 found on PATH; cannot build " ~ name);
            log("Building " ~ name ~ " with dub build --compiler=" ~ buildCompiler ~ "...");
            auto buildRes = execute(
                [dubExe, "build", "--compiler=" ~ buildCompiler, "--skip-registry=all"],
                null,
                Config.none,
                size_t.max,
                pkgDir);
            if (buildRes.status != 0)
            {
                // Retry once without --skip-registry=all in case deps aren't cached.
                buildRes = execute(
                    [dubExe, "build", "--compiler=" ~ buildCompiler],
                    null,
                    Config.none,
                    size_t.max,
                    pkgDir);
            }
            if (buildRes.status != 0)
                throw new Exception("dub build failed for " ~ name ~ ": " ~ buildRes.output.strip());
            builtExe = findToolBinaryInPackage(pkgDir, name);
            if (!builtExe.length)
                throw new Exception("Built " ~ name ~ " binary not found in " ~ pkgDir);
        }

        writeAtomic(dest, cast(ubyte[]) read(builtExe), true);
        auto ver = execute([dest, "--version"]);
        if (ver.status != 0)
            throw new Exception(name ~ " --version failed: " ~ ver.output.strip());
        log("Installed " ~ name ~ " to " ~ dest ~ " (" ~ firstOutputLine(ver.output) ~ ")");
        installed ~= name;
    }

    if (ensureBinDirOnUserPath(binDir))
        log("Added " ~ binDir ~ " to user PATH.");
    return "Installed tools: " ~ joinStrings(installed, ", ");
}

private string joinStrings(string[] items, string sep)
{
    string outStr;
    foreach (i, s; items)
    {
        if (i > 0)
            outStr ~= sep;
        outStr ~= s;
    }
    return outStr;
}

// ---------------------------------------------------------------------------
// Project discovery, DMD/LDC stdlib detection, .winc/config.json, git exclude
// ---------------------------------------------------------------------------

private string findDubProjectRoot(string startPath)
{
    auto abs = startPath.absolutePath().buildNormalizedPath();
    auto cur = (exists(abs) && isDir(abs)) ? abs : abs.dirName;
    auto walk = cur;
    while (true)
    {
        if (exists(buildPath(walk, "dub.json")) || exists(buildPath(walk, "dub.sdl")))
            return walk;
        auto parent = walk.dirName;
        if (parent == walk || !parent.length)
            break;
        walk = parent;
    }
    return cur;
}

private string[] splitQuotedFlags(string raw)
{
    string[] tokens;
    size_t i = 0;
    while (i < raw.length)
    {
        while (i < raw.length && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\r' || raw[i] == '\n'))
            ++i;
        if (i >= raw.length)
            break;
        char quote = 0;
        if (raw[i] == '"' || raw[i] == '\'')
        {
            quote = raw[i];
            ++i;
        }
        auto buf = appender!string();
        while (i < raw.length)
        {
            if (quote != 0)
            {
                if (raw[i] == quote)
                {
                    ++i;
                    break;
                }
                buf.put(raw[i++]);
            }
            else
            {
                if (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\r' || raw[i] == '\n')
                    break;
                buf.put(raw[i++]);
            }
        }
        if (buf.data.length)
            tokens ~= buf.data;
    }
    return tokens;
}

private string[] parseDmdConfImports(string confPath)
{
    auto text = readText(confPath);
    auto confDir = confPath.dirName;
    string section;
    string[] dflags;
    size_t start = 0;
    while (start <= text.length)
    {
        auto nl = text.indexOf('\n', start);
        auto line = (nl < 0 ? text[start .. $] : text[start .. nl]).strip();
        if (line.length && line[0] != ';')
        {
            if (line[0] == '[' && line[$ - 1] == ']')
                section = line[1 .. $ - 1].strip().toLower();
            else if (section == "environment" || section == "environment64" || section == "environment32")
            {
                auto eq = line.indexOf('=');
                if (eq > 0 && line[0 .. eq].strip().toUpper() == "DFLAGS")
                    dflags ~= line[eq + 1 .. $].strip();
            }
        }
        if (nl < 0)
            break;
        start = cast(size_t) nl + 1;
    }

    string[] outPaths;
    bool[string] seen;
    foreach (flags; dflags)
    {
        foreach (tok; splitQuotedFlags(flags))
        {
            if (!tok.startsWith("-I") || tok.length <= 2)
                continue;
            auto rawPath = replaceAllStr(tok[2 .. $], "%@P%", confDir);
            auto norm = buildNormalizedPath(rawPath.absolutePath());
            if (exists(norm) && isDir(norm))
            {
                auto k = normKey(norm);
                if (k !in seen)
                {
                    seen[k] = true;
                    outPaths ~= norm;
                }
            }
        }
    }
    return outPaths;
}

private string replaceAllStr(string s, string from, string to)
{
    if (!from.length)
        return s;
    auto buf = appender!string();
    size_t pos = 0;
    while (pos < s.length)
    {
        auto idx = s.indexOf(from, pos);
        if (idx < 0)
        {
            buf.put(s[pos .. $]);
            break;
        }
        buf.put(s[pos .. cast(size_t) idx]);
        buf.put(to);
        pos = cast(size_t) idx + from.length;
    }
    return buf.data;
}

private string[] detectStdlibImportPaths()
{
    string[] outPaths;
    bool[string] seen;

    void addDir(string p)
    {
        auto norm = buildNormalizedPath(p.absolutePath());
        if (exists(norm) && isDir(norm))
        {
            auto k = normKey(norm);
            if (k !in seen)
            {
                seen[k] = true;
                outPaths ~= norm;
            }
        }
    }

    auto dmd = whichExe("dmd");
    if (dmd.length)
    {
        auto dmdDir = dmd.dirName;
        version (Windows)
            auto confPaths = [buildPath(dmdDir, "sc.ini")];
        else
            auto confPaths = [buildPath(dmdDir, "dmd.conf"), "/etc/dmd.conf"];
        foreach (confPath; confPaths)
        {
            if (exists(confPath) && isFile(confPath))
            {
                foreach (p; parseDmdConfImports(confPath))
                    addDir(p);
                if (outPaths.length)
                    break;
            }
        }
        if (!outPaths.length)
        {
            addDir(buildPath(dmdDir, "..", "..", "src", "phobos"));
            addDir(buildPath(dmdDir, "..", "..", "src", "druntime", "import"));
        }
    }

    if (!outPaths.length)
    {
        auto ldc = whichExe("ldc2");
        if (ldc.length)
        {
            auto ldcDir = ldc.dirName;
            addDir(buildPath(ldcDir, "..", "import"));
            addDir(buildPath(ldcDir, "..", "include", "dlang", "ldc"));
        }
    }

    return outPaths;
}

private string[] extractImportPathsFromDubDescribe(JSONValue data, string[] allowedRoots = null)
{
    string[] result;
    bool[string] seen;
    if (data.type != JSONType.object || "packages" !in data || data["packages"].type != JSONType.array)
        return result;

    foreach (pkg; data["packages"].array)
    {
        if (pkg.type != JSONType.object || "path" !in pkg || pkg["path"].type != JSONType.string)
            continue;
        auto safePkgPath = resolveSafeManifestPath(".", pkg["path"].str, allowedRoots);
        if (!safePkgPath.length)
            continue;
        if ("importPaths" !in pkg || pkg["importPaths"].type != JSONType.array)
            continue;
        foreach (relVal; pkg["importPaths"].array)
        {
            if (relVal.type != JSONType.string)
                continue;
            auto full = resolveSafeManifestPath(safePkgPath, relVal.str, allowedRoots);
            if (!full.length || !exists(full) || !isDir(full))
                continue;
            auto k = normKey(full);
            if (k !in seen)
            {
                seen[k] = true;
                result ~= full;
            }
        }
    }
    return result;
}

private struct DubSdlMeta
{
    string packageName;
    string targetType;
    string targetPath;
    string targetName;
    string workingDirectory;
    string[] importPaths;
    string[] sourcePaths;
}

private string stripDubSdlComments(string input)
{
    auto text = stripBom(input);
    auto outBuf = appender!string();
    size_t i = 0;
    bool inDouble = false;
    bool inBacktick = false;
    while (i < text.length)
    {
        char c = text[i];
        if (inDouble)
        {
            outBuf.put(c);
            if (c == '\\' && i + 1 < text.length)
            {
                outBuf.put(text[i + 1]);
                i += 2;
                continue;
            }
            if (c == '"')
                inDouble = false;
            ++i;
            continue;
        }
        if (inBacktick)
        {
            outBuf.put(c);
            if (c == '`')
                inBacktick = false;
            ++i;
            continue;
        }
        if (c == '"')
        {
            inDouble = true;
            outBuf.put(c);
            ++i;
            continue;
        }
        if (c == '`')
        {
            inBacktick = true;
            outBuf.put(c);
            ++i;
            continue;
        }
        if (c == '/' && i + 1 < text.length && text[i + 1] == '*')
        {
            i += 2;
            while (i + 1 < text.length && !(text[i] == '*' && text[i + 1] == '/'))
                ++i;
            i = (i + 1 < text.length) ? i + 2 : text.length;
            outBuf.put(' ');
            continue;
        }
        if (c == '#'
            || (c == '/' && i + 1 < text.length && text[i + 1] == '/')
            || (c == '-' && i + 1 < text.length && text[i + 1] == '-'))
        {
            while (i < text.length && text[i] != '\n')
                ++i;
            continue;
        }
        outBuf.put(c);
        ++i;
    }
    return outBuf.data;
}

private void tokenizeDubSdlStatement(string stmt, out string directive, out string[] values)
{
    directive = null;
    values = null;
    size_t i = 0;
    while (i < stmt.length)
    {
        while (i < stmt.length && (stmt[i] == ' ' || stmt[i] == '\t' || stmt[i] == '\r'))
            ++i;
        if (i >= stmt.length)
            break;

        if (!directive.length)
        {
            size_t start = i;
            while (i < stmt.length && stmt[i] != ' ' && stmt[i] != '\t' && stmt[i] != '\r'
                && stmt[i] != '"' && stmt[i] != '`' && stmt[i] != '{' && stmt[i] != '}')
                ++i;
            if (i > start)
            {
                directive = stmt[start .. i];
                continue;
            }
            break;
        }

        char c = stmt[i];
        if (c == '"' || c == '`')
        {
            char q = c;
            ++i;
            auto val = appender!string();
            while (i < stmt.length && stmt[i] != q)
            {
                if (q == '"' && stmt[i] == '\\' && i + 1 < stmt.length)
                {
                    ++i;
                    char esc = stmt[i++];
                    if (esc == 'n')
                        val.put('\n');
                    else if (esc == 't')
                        val.put('\t');
                    else if (esc == 'r')
                        val.put('\r');
                    else
                        val.put(esc);
                }
                else
                {
                    val.put(stmt[i++]);
                }
            }
            if (i < stmt.length && stmt[i] == q)
                ++i;
            values ~= val.data;
            continue;
        }

        // Skip attribute tokens like platform="windows" or unquoted words.
        bool isAttr = false;
        while (i < stmt.length && stmt[i] != ' ' && stmt[i] != '\t' && stmt[i] != '\r')
        {
            if (stmt[i] == '=')
            {
                isAttr = true;
                ++i;
                if (i < stmt.length && (stmt[i] == '"' || stmt[i] == '`'))
                {
                    char q = stmt[i++];
                    while (i < stmt.length && stmt[i] != q)
                    {
                        if (q == '"' && stmt[i] == '\\' && i + 1 < stmt.length)
                            i += 2;
                        else
                            ++i;
                    }
                    if (i < stmt.length && stmt[i] == q)
                        ++i;
                }
                continue;
            }
            if (stmt[i] == '{' || stmt[i] == '}')
                break;
            ++i;
        }
        if (isAttr)
            continue;
        if (i < stmt.length && (stmt[i] == '{' || stmt[i] == '}'))
            ++i;
    }
}

private DubSdlMeta parseDubSdl(string text)
{
    DubSdlMeta meta;
    auto clean = stripDubSdlComments(text);
    int braceDepth = 0;
    int configCount = 0;
    bool inFirstConfig = false;

    void applyStatement(string rawStmt)
    {
        auto stmt = rawStmt.strip();
        if (!stmt.length)
            return;
        string directive;
        string[] vals;
        tokenizeDubSdlStatement(stmt, directive, vals);
        if (!directive.length || !vals.length)
            return;

        if (braceDepth == 0)
        {
            switch (directive)
            {
            case "name":
                if (!meta.packageName.length)
                    meta.packageName = vals[0];
                break;
            case "targetType":
                if (!meta.targetType.length)
                    meta.targetType = vals[0];
                break;
            case "targetName":
                if (!meta.targetName.length)
                    meta.targetName = vals[0];
                break;
            case "targetPath":
                if (!meta.targetPath.length)
                    meta.targetPath = vals[0];
                break;
            case "workingDirectory":
                if (!meta.workingDirectory.length)
                    meta.workingDirectory = vals[0];
                break;
            case "importPaths":
                meta.importPaths ~= vals;
                break;
            case "sourcePaths":
                meta.sourcePaths ~= vals;
                break;
            default:
                break;
            }
        }
        else if (inFirstConfig && braceDepth == 1)
        {
            switch (directive)
            {
            case "targetType":
                if (!meta.targetType.length)
                    meta.targetType = vals[0];
                break;
            case "targetName":
                if (!meta.targetName.length)
                    meta.targetName = vals[0];
                break;
            case "targetPath":
                if (!meta.targetPath.length)
                    meta.targetPath = vals[0];
                break;
            case "workingDirectory":
                if (!meta.workingDirectory.length)
                    meta.workingDirectory = vals[0];
                break;
            default:
                break;
            }
        }
    }

    auto stmtBuf = appender!string();
    bool inDouble = false;
    bool inBacktick = false;
    for (size_t i = 0; i < clean.length; ++i)
    {
        char c = clean[i];
        if (inDouble)
        {
            stmtBuf.put(c);
            if (c == '\\' && i + 1 < clean.length)
            {
                stmtBuf.put(clean[++i]);
                continue;
            }
            if (c == '"')
                inDouble = false;
            continue;
        }
        if (inBacktick)
        {
            stmtBuf.put(c);
            if (c == '`')
                inBacktick = false;
            continue;
        }
        if (c == '"')
        {
            inDouble = true;
            stmtBuf.put(c);
            continue;
        }
        if (c == '`')
        {
            inBacktick = true;
            stmtBuf.put(c);
            continue;
        }
        if (c == '\n' || c == ';')
        {
            applyStatement(stmtBuf.data);
            stmtBuf = appender!string();
            continue;
        }
        if (c == '{')
        {
            auto header = stmtBuf.data.strip();
            stmtBuf = appender!string();
            if (braceDepth == 0)
            {
                string directive;
                string[] vals;
                tokenizeDubSdlStatement(header, directive, vals);
                if (directive == "configuration")
                {
                    ++configCount;
                    inFirstConfig = (configCount == 1);
                }
            }
            ++braceDepth;
            continue;
        }
        if (c == '}')
        {
            applyStatement(stmtBuf.data);
            stmtBuf = appender!string();
            if (braceDepth > 0)
                --braceDepth;
            if (braceDepth == 0)
                inFirstConfig = false;
            continue;
        }
        stmtBuf.put(c);
    }
    applyStatement(stmtBuf.data);
    return meta;
}

private string[] packageImportDirs(string pkgDir, string[] allowedRoots)
{
    string[] outDirs;
    bool[string] seen;

    void addDir(string rel)
    {
        auto full = resolveSafeManifestPath(pkgDir, rel, allowedRoots);
        if (!full.length || !exists(full) || !isDir(full))
            return;
        auto k = normKey(full);
        if (k !in seen)
        {
            seen[k] = true;
            outDirs ~= full;
        }
    }

    auto dubJson = buildPath(pkgDir, "dub.json");
    auto dubSdl = buildPath(pkgDir, "dub.sdl");
    if (exists(dubJson) && isFile(dubJson))
    {
        try
        {
            auto txt = stripBom(readText(dubJson));
            auto meta = parseJSON(txt);
            if (meta.type == JSONType.object)
            {
                foreach (key; ["importPaths", "sourcePaths"])
                {
                    if (key in meta && meta[key].type == JSONType.array)
                    {
                        foreach (rel; meta[key].array)
                        {
                            if (rel.type == JSONType.string)
                                addDir(rel.str);
                        }
                    }
                }
            }
        }
        catch (Exception)
        {}
    }
    else if (exists(dubSdl) && isFile(dubSdl))
    {
        try
        {
            auto meta = parseDubSdl(readText(dubSdl));
            foreach (rel; meta.importPaths)
                addDir(rel);
            foreach (rel; meta.sourcePaths)
                addDir(rel);
        }
        catch (Exception)
        {}
    }
    if (!outDirs.length)
    {
        foreach (sub; ["source", "src", "import"])
            addDir(sub);
    }
    return outDirs;
}

private string stripBom(string s)
{
    if (s.length >= 3 && s[0] == '\xEF' && s[1] == '\xBB' && s[2] == '\xBF')
        return s[3 .. $];
    return s;
}

private string[] fallbackImportPaths(string projectRoot)
{
    string[] result;
    bool[string] seen;
    auto caches = dubCacheRoots();
    string[] allowedRoots = [projectRoot] ~ caches;

    void addDir(string p)
    {
        auto norm = resolveSafeManifestPath(projectRoot, p, allowedRoots);
        if (!norm.length || !exists(norm) || !isDir(norm))
            return;
        auto k = normKey(norm);
        if (k !in seen)
        {
            seen[k] = true;
            result ~= norm;
        }
    }

    foreach (p; packageImportDirs(projectRoot, allowedRoots))
        addDir(p);

    auto selections = buildPath(projectRoot, "dub.selections.json");
    if (exists(selections) && isFile(selections))
    {
        try
        {
            auto data = parseJSON(stripBom(readText(selections)));
            if (data.type == JSONType.object && "versions" in data && data["versions"].type == JSONType.object)
            {
                foreach (name, ver; data["versions"].object)
                {
                    auto colon = name.indexOf(':');
                    auto basePkg = colon >= 0 ? name[0 .. colon] : name;
                    if (ver.type == JSONType.object && "path" in ver && ver["path"].type == JSONType.string)
                    {
                        auto depDir = resolveSafeManifestPath(projectRoot, ver["path"].str, allowedRoots);
                        if (!depDir.length)
                            continue;
                        foreach (p; packageImportDirs(depDir, allowedRoots))
                            addDir(p);
                    }
                    else if (ver.type == JSONType.string)
                    {
                        auto v = ver.str;
                        if (!isSafeDubPathSegment(basePkg) || !isSafeDubPathSegment(v))
                            continue;
                        foreach (cache; caches)
                        {
                            string found;
                            foreach (cand; [
                                buildPath(cache, basePkg, v, basePkg),
                                buildPath(cache, basePkg, v),
                                buildPath(cache, basePkg ~ "-" ~ v, basePkg),
                                buildPath(cache, basePkg ~ "-" ~ v),
                            ])
                            {
                                if (!isPathWithinRoot(cand, cache))
                                    continue;
                                if (exists(cand) && isDir(cand))
                                {
                                    found = cand;
                                    break;
                                }
                            }
                            if (found.length)
                            {
                                foreach (p; packageImportDirs(found, allowedRoots))
                                    addDir(p);
                                break;
                            }
                        }
                    }
                }
            }
        }
        catch (Exception)
        {}
    }
    return result;
}

private bool isUnescapedQuote(string s, size_t pos)
{
    size_t bs = 0;
    size_t k = pos;
    while (k > 0 && s[k - 1] == '\\')
    {
        ++bs;
        --k;
    }
    return (bs & 1) == 0;
}

private string fixWindowsFileUris(string jsonText)
{
    string outStr;
    size_t i = 0;
    while (i < jsonText.length)
    {
        auto idx = jsonText.indexOf(`"file:`, i);
        if (idx < 0)
        {
            outStr ~= jsonText[i .. $];
            break;
        }
        size_t pos = cast(size_t) idx;
        if (!isUnescapedQuote(jsonText, pos))
        {
            outStr ~= jsonText[i .. pos + 1];
            i = pos + 1;
            continue;
        }
        size_t after = pos + `"file:`.length;
        // Match both standard `"file://` and std.json-escaped `"file:\/\/`.
        int slashes = 0;
        while (after < jsonText.length && slashes < 2)
        {
            if (jsonText[after] == '/')
            {
                ++after;
                ++slashes;
            }
            else if (after + 1 < jsonText.length && jsonText[after] == '\\' && jsonText[after + 1] == '/')
            {
                after += 2;
                ++slashes;
            }
            else
            {
                break;
            }
        }
        if (slashes != 2 || after + 1 >= jsonText.length)
        {
            outStr ~= jsonText[i .. (after > pos ? after : pos + 1)];
            i = (after > pos ? after : pos + 1);
            continue;
        }
        char drive = jsonText[after];
        bool isDrive = (drive >= 'A' && drive <= 'Z') || (drive >= 'a' && drive <= 'z');
        size_t afterColon = 0;
        if (isDrive)
        {
            if (after + 3 < jsonText.length && jsonText[after + 1] == '%' && jsonText[after + 2] == '3'
                && (jsonText[after + 3] == 'A' || jsonText[after + 3] == 'a'))
                afterColon = after + 4;
            else if (jsonText[after + 1] == ':')
                afterColon = after + 2;
        }
        bool hasSep = false;
        if (afterColon > 0 && afterColon < jsonText.length)
        {
            if (jsonText[afterColon] == '/')
                hasSep = true;
            else if (afterColon + 1 < jsonText.length && jsonText[afterColon] == '\\'
                && (jsonText[afterColon + 1] == '\\' || jsonText[afterColon + 1] == '/'))
                hasSep = true;
            else if (afterColon + 2 < jsonText.length && jsonText[afterColon] == '%' && jsonText[afterColon + 1] == '5'
                && (jsonText[afterColon + 2] == 'C' || jsonText[afterColon + 2] == 'c'))
                hasSep = true;
        }
        if (!hasSep)
        {
            outStr ~= jsonText[i .. after];
            i = after;
            continue;
        }

        outStr ~= jsonText[i .. pos];
        char upperDrive = (drive >= 'a' && drive <= 'z') ? cast(char)(drive - 32) : drive;
        outStr ~= "\"file:///";
        outStr ~= upperDrive;
        outStr ~= ':';

        size_t j = afterColon;
        while (j < jsonText.length)
        {
            char c = jsonText[j];
            if (c == '"')
            {
                outStr ~= '"';
                ++j;
                break;
            }
            if (c == '%' && j + 2 < jsonText.length && jsonText[j + 1] == '5'
                && (jsonText[j + 2] == 'C' || jsonText[j + 2] == 'c'))
            {
                outStr ~= '/';
                j += 3;
            }
            else if (c == '\\' && j + 1 < jsonText.length && (jsonText[j + 1] == '\\' || jsonText[j + 1] == '/'))
            {
                outStr ~= '/';
                j += 2;
            }
            else
            {
                outStr ~= c;
                ++j;
            }
        }
        i = j;
    }
    return outStr;
}

private string toDcdWindowsFileUris(string jsonText)
{
    string outStr;
    size_t i = 0;
    while (i < jsonText.length)
    {
        auto idx = jsonText.indexOf(`"file:`, i);
        if (idx < 0)
        {
            outStr ~= jsonText[i .. $];
            break;
        }
        size_t pos = cast(size_t) idx;
        if (!isUnescapedQuote(jsonText, pos))
        {
            outStr ~= jsonText[i .. pos + 1];
            i = pos + 1;
            continue;
        }
        size_t after = pos + `"file:`.length;
        int slashes = 0;
        while (after < jsonText.length && slashes < 3)
        {
            if (jsonText[after] == '/')
            {
                ++after;
                ++slashes;
            }
            else if (after + 1 < jsonText.length && jsonText[after] == '\\' && jsonText[after + 1] == '/')
            {
                after += 2;
                ++slashes;
            }
            else
            {
                break;
            }
        }
        if (slashes != 3 || after + 1 >= jsonText.length)
        {
            outStr ~= jsonText[i .. (after > pos ? after : pos + 1)];
            i = (after > pos ? after : pos + 1);
            continue;
        }
        char drive = jsonText[after];
        bool isDrive = (drive >= 'A' && drive <= 'Z') || (drive >= 'a' && drive <= 'z');
        size_t afterColon = 0;
        if (isDrive)
        {
            if (after + 3 < jsonText.length && jsonText[after + 1] == '%' && jsonText[after + 2] == '3'
                && (jsonText[after + 3] == 'A' || jsonText[after + 3] == 'a'))
                afterColon = after + 4;
            else if (jsonText[after + 1] == ':')
                afterColon = after + 2;
        }
        size_t afterSep = 0;
        if (afterColon > 0 && afterColon < jsonText.length)
        {
            if (jsonText[afterColon] == '/')
                afterSep = afterColon + 1;
            else if (afterColon + 1 < jsonText.length && jsonText[afterColon] == '\\' && jsonText[afterColon + 1] == '/')
                afterSep = afterColon + 2;
        }
        if (afterSep == 0)
        {
            outStr ~= jsonText[i .. after];
            i = after;
            continue;
        }

        outStr ~= jsonText[i .. pos];
        outStr ~= "\"file://";
        outStr ~= drive;
        outStr ~= ":/";

        size_t j = afterSep;
        while (j < jsonText.length)
        {
            char c = jsonText[j];
            if (c == '\\' && j + 1 < jsonText.length)
            {
                if (jsonText[j + 1] == '/')
                    outStr ~= '/';
                else
                    outStr ~= jsonText[j .. j + 2];
                j += 2;
            }
            else if (c == '"')
            {
                outStr ~= '"';
                ++j;
                break;
            }
            else
            {
                outStr ~= c;
                ++j;
            }
        }
        i = j;
    }
    return outStr;
}

private bool isStdlibMissingPopup(string jsonText)
{
    return (jsonText.canFind(`"window/showMessage"`) || jsonText.canFind(`"window\/showMessage"`))
        && jsonText.canFind("DCD could not locate the D standard library");
}

private struct DubProjectInfo
{
    string[] importPaths;
    string packageName;
    string targetType;
    string targetPath;
    string targetName;
    string workingDirectory;
}

private bool isLibraryTargetType(string targetType)
{
    auto t = targetType.toLower();
    return t == "library" || t == "staticlibrary" || t == "dynamiclibrary" || t == "sourcelibrary";
}

private string toForwardSlashes(string p)
{
    return replaceAllStr(p, `\`, "/");
}

private DubProjectInfo extractDubProjectInfo(JSONValue data, string projectRoot, string[] allowedRoots = null)
{
    DubProjectInfo info;
    info.importPaths = extractImportPathsFromDubDescribe(data, allowedRoots);
    if (data.type != JSONType.object)
        return info;

    auto rootKey = normKey(projectRoot);
    if ("packages" in data && data["packages"].type == JSONType.array)
    {
        foreach (pkg; data["packages"].array)
        {
            if (pkg.type != JSONType.object || "path" !in pkg || pkg["path"].type != JSONType.string)
                continue;
            if (normKey(pkg["path"].str) == rootKey)
            {
                if ("name" in pkg && pkg["name"].type == JSONType.string)
                    info.packageName = pkg["name"].str;
                if ("targetType" in pkg && pkg["targetType"].type == JSONType.string)
                    info.targetType = pkg["targetType"].str;
                if ("targetPath" in pkg && pkg["targetPath"].type == JSONType.string)
                    info.targetPath = pkg["targetPath"].str;
                if ("targetName" in pkg && pkg["targetName"].type == JSONType.string)
                    info.targetName = pkg["targetName"].str;
                if ("workingDirectory" in pkg && pkg["workingDirectory"].type == JSONType.string)
                    info.workingDirectory = pkg["workingDirectory"].str;
                break;
            }
        }
    }
    if (!info.packageName.length && "rootPackage" in data && data["rootPackage"].type == JSONType.string)
        info.packageName = data["rootPackage"].str;
    return info;
}

private void fillDubInfoFallback(string projectRoot, ref DubProjectInfo info)
{
    auto dubJson = buildPath(projectRoot, "dub.json");
    auto dubSdl = buildPath(projectRoot, "dub.sdl");
    if (exists(dubJson) && isFile(dubJson))
    {
        try
        {
            auto meta = parseJSON(stripBom(readText(dubJson)));
            if (meta.type != JSONType.object)
                return;
            if (!info.packageName.length && "name" in meta && meta["name"].type == JSONType.string)
                info.packageName = meta["name"].str;
            if (!info.targetType.length && "targetType" in meta && meta["targetType"].type == JSONType.string)
                info.targetType = meta["targetType"].str;
            if (!info.targetPath.length && "targetPath" in meta && meta["targetPath"].type == JSONType.string)
                info.targetPath = meta["targetPath"].str;
            if (!info.targetName.length && "targetName" in meta && meta["targetName"].type == JSONType.string)
                info.targetName = meta["targetName"].str;
            if (!info.workingDirectory.length && "workingDirectory" in meta && meta["workingDirectory"].type == JSONType.string)
                info.workingDirectory = meta["workingDirectory"].str;
            if ("configurations" in meta && meta["configurations"].type == JSONType.array && meta["configurations"].array.length > 0)
            {
                auto cfg0 = meta["configurations"].array[0];
                if (cfg0.type == JSONType.object)
                {
                    if (!info.targetType.length && "targetType" in cfg0 && cfg0["targetType"].type == JSONType.string)
                        info.targetType = cfg0["targetType"].str;
                    if (!info.targetPath.length && "targetPath" in cfg0 && cfg0["targetPath"].type == JSONType.string)
                        info.targetPath = cfg0["targetPath"].str;
                    if (!info.targetName.length && "targetName" in cfg0 && cfg0["targetName"].type == JSONType.string)
                        info.targetName = cfg0["targetName"].str;
                }
            }
            if (!info.targetName.length)
                info.targetName = info.packageName;
        }
        catch (Exception)
        {}
    }
    else if (exists(dubSdl) && isFile(dubSdl))
    {
        try
        {
            auto meta = parseDubSdl(readText(dubSdl));
            if (!info.packageName.length)
                info.packageName = meta.packageName;
            if (!info.targetType.length)
                info.targetType = meta.targetType;
            if (!info.targetPath.length)
                info.targetPath = meta.targetPath;
            if (!info.targetName.length)
                info.targetName = meta.targetName;
            if (!info.workingDirectory.length)
                info.workingDirectory = meta.workingDirectory;
            if (!info.targetName.length)
                info.targetName = info.packageName;
        }
        catch (Exception)
        {}
    }
}

private DubProjectInfo collectProjectInfo(string projectRoot, bool allowDubDescribe = false, bool skipRegistry = true)
{
    DubProjectInfo info;
    bool hasDub = exists(buildPath(projectRoot, "dub.json")) || exists(buildPath(projectRoot, "dub.sdl"));
    if (allowDubDescribe && hasDub)
    {
        auto dubExe = whichExe("dub");
        if (dubExe.length)
        {
            string[] args = skipRegistry
                ? [dubExe, "describe", "--skip-registry=all"]
                : [dubExe, "describe"];
            try
            {
                auto res = runCapture(args, projectRoot);
                if (res.status == 0 && res.output.length)
                {
                    auto start = res.output.indexOf('{');
                    if (start >= 0)
                    {
                        auto data = parseJSON(res.output[start .. $]);
                        info = extractDubProjectInfo(data, projectRoot, [projectRoot] ~ dubCacheRoots());
                    }
                }
            }
            catch (Exception)
            {}
        }
    }

    if (!info.importPaths.length)
        info.importPaths = fallbackImportPaths(projectRoot);
    if (hasDub)
        fillDubInfoFallback(projectRoot, info);

    bool[string] seen;
    foreach (p; info.importPaths)
        seen[normKey(p)] = true;
    foreach (stdDir; detectStdlibImportPaths())
    {
        auto k = normKey(stdDir);
        if (k !in seen)
        {
            seen[k] = true;
            info.importPaths ~= stdDir;
        }
    }
    return info;
}

private string[] collectImportPaths(string projectRoot, bool allowDubDescribe = true, bool skipRegistry = true)
{
    return collectProjectInfo(projectRoot, allowDubDescribe, skipRegistry).importPaths;
}

private string buildDubCommandLine(string subcmd, string compiler, string dubConfig, bool skipRegistry, string dubBuildType = null)
{
    auto comp = compiler.strip().length ? compiler.strip() : "dmd";
    auto line = "dub " ~ subcmd ~ " --compiler=" ~ comp;
    auto cfg = dubConfig.strip();
    if (cfg.length)
    {
        if (cfg.canFind(' ') || cfg.canFind('\t'))
            line ~= ` --config="` ~ cfg ~ `"`;
        else
            line ~= " --config=" ~ cfg;
    }
    auto bt = dubBuildType.strip();
    if (bt.length)
    {
        if (bt.canFind(' ') || bt.canFind('\t'))
            line ~= ` --build="` ~ bt ~ `"`;
        else
            line ~= " --build=" ~ bt;
    }
    if (skipRegistry)
        line ~= " --skip-registry=all";
    return line;
}

private bool ensureDebugRunJson(
    string projectRoot,
    DubProjectInfo info,
    string compiler = "dmd",
    string dubConfig = null,
    bool skipRegistry = true,
    string dubBuildType = null)
{
    auto tType = info.targetType.toLower();
    if (tType != "executable" && !(tType == "autodetect" && info.targetName.length))
        return false;
    if (!info.targetName.length || !isSafeDubPathSegment(info.targetName))
        return false;
    if (!isSafeRelativeProjectSubpath(projectRoot, info.targetPath))
        return false;
    if (!isSafeRelativeProjectSubpath(projectRoot, info.workingDirectory))
        return false;

    auto runPath = buildPath(projectRoot, ".winc", "run.json");
    JSONValue existing = parseJSON(`{}`);
    if (exists(runPath) && isFile(runPath))
    {
        try
        {
            existing = parseJSON(stripBom(readText(runPath)));
            if (existing.type != JSONType.object)
                return false;
            if ("debug" in existing && existing["debug"].type == JSONType.array && existing["debug"].array.length > 0)
                return false;
        }
        catch (Exception)
        {
            return false;
        }
    }

    auto binName = info.targetName.endsWith(EXE_SUFFIX) ? info.targetName : (info.targetName ~ EXE_SUFFIX);
    auto relProgram = info.targetPath.length
        ? toForwardSlashes(buildPath(info.targetPath, binName))
        : toForwardSlashes(binName);
    auto relCwd = info.workingDirectory.length
        ? toForwardSlashes(info.workingDirectory)
        : (info.targetPath.length ? toForwardSlashes(info.targetPath) : ".");

    JSONValue entry = parseJSON(`{}`);
    entry["name"] = JSONValue("Debug " ~ (info.packageName.length ? info.packageName : info.targetName));
    entry["type"] = JSONValue("lldb");
    entry["request"] = JSONValue("launch");
    entry["build"] = JSONValue(buildDubCommandLine("build", compiler, dubConfig, skipRegistry, dubBuildType));
    entry["program"] = JSONValue(relProgram);
    entry["cwd"] = JSONValue(relCwd);

    existing["debug"] = JSONValue([entry]);
    writeAtomic(runPath, cast(const(ubyte)[]) (existing.toPrettyString() ~ "\n"), false);
    return true;
}

private int runDubCmd(string subcmd, string targetDir, string compiler, string dubConfig, bool skipRegistry, string dubBuildType = null)
{
    auto projectRoot = findDubProjectRoot(targetDir);
    auto dubExe = whichExe("dub");
    if (!dubExe.length)
    {
        stderr.writeln("Error: dub not found on PATH.");
        return 1;
    }

    string[] cmd = [dubExe, subcmd];
    if (subcmd != "clean")
    {
        cmd ~= "--compiler=" ~ (compiler.strip().length ? compiler.strip() : "dmd");
        auto cfg = dubConfig.strip();
        if (cfg.length)
            cmd ~= "--config=" ~ cfg;
        auto bt = dubBuildType.strip();
        if (bt.length)
            cmd ~= "--build=" ~ bt;
        if (skipRegistry)
            cmd ~= "--skip-registry=all";
    }
    return wait(spawnProcess(cmd, stdin, stdout, stderr, null, Config.none, projectRoot));
}

private bool hasDubManifest(string dir)
{
    return exists(buildPath(dir, "dub.json")) || exists(buildPath(dir, "dub.sdl"));
}

private string[] compilerStdlibRoots()
{
    string[] roots;
    bool[string] seen;
    void addRoot(string p)
    {
        if (!p.length)
            return;
        auto norm = buildNormalizedPath(p);
        auto k = normKey(norm);
        if (k !in seen)
        {
            seen[k] = true;
            roots ~= norm;
        }
    }
    foreach (p; detectStdlibImportPaths())
    {
        addRoot(p);
        if (baseName(p).toLower() == "import")
            addRoot(p.dirName);
    }
    return roots;
}

private string[] externalReadOnlyRoots()
{
    return dubCacheRootCandidates() ~ compilerStdlibRoots();
}

private string resolveSmartRunProjectRoot(string filePath, string workspaceRoot, string[] externalRoots)
{
    auto absFile = filePath.absolutePath().buildNormalizedPath();
    auto wsTrim = workspaceRoot.strip();
    if (wsTrim.length)
    {
        auto wsRoot = wsTrim.absolutePath().buildNormalizedPath();
        if (!isPathWithinRoot(absFile, wsRoot))
        {
            auto wsDubRoot = findDubProjectRoot(wsRoot);
            if (hasDubManifest(wsDubRoot) && !isPathWithinAnyRoot(wsDubRoot, externalRoots))
                return wsDubRoot;
        }
    }
    auto fileDubRoot = findDubProjectRoot(absFile);
    if (hasDubManifest(fileDubRoot) && !isPathWithinAnyRoot(fileDubRoot, externalRoots))
        return fileDubRoot;
    return null;
}

private int runSmart(string filePath, string compiler, string dubConfig, bool skipRegistry, string workspaceRoot = null, string dubBuildType = null)
{
    import std.stdio : writeln;
    auto absFile = filePath.absolutePath().buildNormalizedPath();
    auto projectRoot = resolveSmartRunProjectRoot(absFile, workspaceRoot, externalReadOnlyRoots());

    if (projectRoot.length)
    {
        auto dubExe = whichExe("dub");
        if (!dubExe.length)
        {
            stderr.writeln("Error: dub not found on PATH.");
            return 1;
        }
        auto info = collectProjectInfo(projectRoot, true, skipRegistry);
        string[] cmd = [dubExe];
        if (isLibraryTargetType(info.targetType))
        {
            writeln("Library package (", info.targetType, ") - running dub test...");
            stdout.flush();
            cmd ~= "test";
        }
        else
        {
            cmd ~= "run";
        }
        cmd ~= "--compiler=" ~ (compiler.strip().length ? compiler.strip() : "dmd");
        auto cfg = dubConfig.strip();
        if (cfg.length)
            cmd ~= "--config=" ~ cfg;
        auto bt = dubBuildType.strip();
        if (bt.length)
            cmd ~= "--build=" ~ bt;
        if (skipRegistry)
            cmd ~= "--skip-registry=all";
        return wait(spawnProcess(cmd, stdin, stdout, stderr, null, Config.none, projectRoot));
    }

    auto rdmdExe = whichExe("rdmd");
    if (!rdmdExe.length)
    {
        stderr.writeln("Error: rdmd not found on PATH.");
        return 1;
    }
    return wait(spawnProcess([rdmdExe, absFile], stdin, stdout, stderr, null, Config.none, absFile.dirName));
}

private bool hasDSources(string projectRoot)
{
    foreach (folder; [projectRoot, buildPath(projectRoot, "source"), buildPath(projectRoot, "src")])
    {
        if (!exists(folder) || !isDir(folder))
            continue;
        try
        {
            foreach (entry; dirEntries(folder, SpanMode.shallow))
            {
                if (!entry.isFile)
                    continue;
                auto ext = entry.name.extension.toLower();
                if (ext == ".d" || ext == ".di")
                    return true;
            }
        }
        catch (Exception)
        {}
    }
    return false;
}

private bool ensureGitExcludeWinc(string projectRoot)
{
    auto dotGit = buildPath(projectRoot, ".git");
    string gitDir;
    if (exists(dotGit) && isDir(dotGit))
    {
        gitDir = dotGit;
    }
    else if (exists(dotGit) && isFile(dotGit))
    {
        try
        {
            auto txt = stripBom(readText(dotGit)).strip();
            if (txt.startsWith("gitdir:"))
            {
                auto target = txt["gitdir:".length .. $].strip();
                gitDir = resolveSafeManifestPath(projectRoot, target, [projectRoot]);
            }
        }
        catch (Exception)
        {
            return false;
        }
    }
    if (!gitDir.length || !exists(gitDir) || !isDir(gitDir))
        return false;
    auto headPath = buildPath(gitDir, "HEAD");
    if (!exists(headPath) || !isFile(headPath))
        return false;

    auto infoDir = buildPath(gitDir, "info");
    auto excludePath = buildPath(infoDir, "exclude");
    string content;
    if (exists(excludePath) && isFile(excludePath))
    {
        content = stripBom(readText(excludePath));
        size_t start = 0;
        while (start <= content.length)
        {
            auto nl = content.indexOf('\n', start);
            auto line = (nl < 0 ? content[start .. $] : content[start .. nl]).strip();
            if (line == ".winc/" || line == ".winc")
                return false;
            if (nl < 0)
                break;
            start = cast(size_t) nl + 1;
        }
    }

    if (!exists(infoDir))
        mkdirRecurse(infoDir);
    if (content.length && content[$ - 1] != '\n')
        content ~= "\n";
    content ~= "# Local Winc editor settings (auto-added by fixn0ll.dlang-dcd)\n.winc/\n";
    writeAtomic(excludePath, cast(const(ubyte)[]) content, false);
    return true;
}

private JSONValue ensureObject(ref JSONValue parent, string key)
{
    if (parent.type != JSONType.object)
        parent = parseJSON(`{}`);
    if (key !in parent || parent[key].type != JSONType.object)
        parent[key] = parseJSON(`{}`);
    return parent[key];
}

private bool looksLikeDubVersion(string s)
{
    if (!s.length)
        return false;
    return s[0] == '~' || (s[0] >= '0' && s[0] <= '9');
}

private bool looksLikeSemverOrBranch(string s)
{
    if (!s.length)
        return false;
    if (s[0] == '~')
        return true;
    size_t i = 0;
    while (i < s.length && s[i] >= '0' && s[i] <= '9')
        ++i;
    return i > 0 && i + 1 < s.length && s[i] == '.' && s[i + 1] >= '0' && s[i + 1] <= '9';
}

private bool extractDubCachePkgVer(string candidate, string[] cacheRoots, out string pkg, out string ver)
{
    pkg = null;
    ver = null;
    auto c = canonicalComparePath(candidate);
    if (!c.length)
        return false;

    foreach (root; cacheRoots)
    {
        if (!isPathWithinRoot(candidate, root))
            continue;
        auto r = canonicalComparePath(root);
        if (c.length <= r.length)
            continue;

        auto tail = c[r.length .. $];
        string[] segs;
        size_t i = 0;
        while (i < tail.length)
        {
            while (i < tail.length && isPathSlash(tail[i]))
                ++i;
            if (i >= tail.length)
                break;
            size_t start = i;
            while (i < tail.length && !isPathSlash(tail[i]))
                ++i;
            segs ~= tail[start .. i];
        }
        if (!segs.length)
            continue;

        // Modern DUB cache layout: <cache>/<pkg>/<ver>/...
        if (segs.length >= 2 && looksLikeDubVersion(segs[1]))
        {
            pkg = segs[0];
            ver = segs[1];
            return true;
        }

        // Legacy DUB cache layout: <cache>/<pkg>-<ver>/...
        auto first = segs[0];
        for (size_t k = 1; k + 1 < first.length; ++k)
        {
            if (first[k] == '-' && looksLikeSemverOrBranch(first[k + 1 .. $]))
            {
                pkg = first[0 .. k];
                ver = first[k + 1 .. $];
                return true;
            }
        }
    }
    return false;
}

private JSONValue mergeWincProjectConfig(
    JSONValue existing,
    string[] importPaths,
    string dscannerExe,
    string dscannerIni,
    string dfmtExe,
    string[] managedCacheRoots = null)
{
    JSONValue merged = (existing.type == JSONType.object) ? parseJSON(existing.toString()) : parseJSON(`{}`);
    auto lsp = ensureObject(merged, "lsp");
    auto servers = ensureObject(lsp, "servers");
    auto dcd = ensureObject(servers, "dcd-server");
    auto initOpts = ensureObject(dcd, "initializationOptions");

    bool[string][string] activeVersionsByPkg;
    if (managedCacheRoots.length)
    {
        foreach (p; importPaths)
        {
            string pkg;
            string ver;
            if (extractDubCachePkgVer(p, managedCacheRoots, pkg, ver))
                activeVersionsByPkg[pkg][ver] = true;
        }
    }

    JSONValue[] pathVals;
    bool[string] seenPaths;
    if ("importPaths" in initOpts && initOpts["importPaths"].type == JSONType.array)
    {
        foreach (val; initOpts["importPaths"].array)
        {
            if (val.type != JSONType.string || !val.str.length)
                continue;
            // Prune only other versions of a package that was found again so subpackage
            // paths discovered by `dub describe` (e.g. vibe-d:http) survive static refreshes.
            if (managedCacheRoots.length)
            {
                string oldPkg;
                string oldVer;
                if (extractDubCachePkgVer(val.str, managedCacheRoots, oldPkg, oldVer))
                {
                    auto activeVers = oldPkg in activeVersionsByPkg;
                    if (activeVers !is null && (oldVer !in *activeVers))
                        continue;
                }
            }
            auto k = normKey(val.str);
            if (k !in seenPaths)
            {
                seenPaths[k] = true;
                pathVals ~= val;
            }
        }
    }
    foreach (p; importPaths)
    {
        if (!p.length)
            continue;
        auto k = normKey(p);
        if (k !in seenPaths)
        {
            seenPaths[k] = true;
            pathVals ~= JSONValue(p);
        }
    }
    initOpts["importPaths"] = JSONValue(pathVals);

    if (dscannerExe.length)
    {
        if ("dscanner" !in initOpts)
        {
            JSONValue ds = parseJSON(`{}`);
            ds["enabled"] = JSONValue(true);
            ds["executable"] = JSONValue(dscannerExe);
            if (dscannerIni.length && exists(dscannerIni) && isFile(dscannerIni))
                ds["configFile"] = JSONValue(dscannerIni);
            initOpts["dscanner"] = ds;
        }
        else if (initOpts["dscanner"].type == JSONType.object)
        {
            auto ds = initOpts["dscanner"];
            bool disabled = ("enabled" in ds && ds["enabled"].type == JSONType.false_);
            if (!disabled)
            {
                if ("enabled" !in ds)
                    ds["enabled"] = JSONValue(true);
                if ("executable" !in ds || ds["executable"].type != JSONType.string || !ds["executable"].str.strip().length)
                    ds["executable"] = JSONValue(dscannerExe);
                if (dscannerIni.length && exists(dscannerIni) && isFile(dscannerIni)
                    && ("configFile" !in ds || ds["configFile"].type != JSONType.string || !ds["configFile"].str.strip().length))
                    ds["configFile"] = JSONValue(dscannerIni);
                initOpts["dscanner"] = ds;
            }
        }
    }

    if (dfmtExe.length)
    {
        if ("dfmt" !in initOpts)
        {
            JSONValue df = parseJSON(`{}`);
            df["enabled"] = JSONValue(true);
            df["executable"] = JSONValue(dfmtExe);
            initOpts["dfmt"] = df;
        }
        else if (initOpts["dfmt"].type == JSONType.object)
        {
            auto df = initOpts["dfmt"];
            bool disabled = ("enabled" in df && df["enabled"].type == JSONType.false_);
            if (!disabled)
            {
                if ("enabled" !in df)
                    df["enabled"] = JSONValue(true);
                if ("executable" !in df || df["executable"].type != JSONType.string || !df["executable"].str.strip().length)
                    df["executable"] = JSONValue(dfmtExe);
                initOpts["dfmt"] = df;
            }
        }
    }

    dcd["initializationOptions"] = initOpts;
    servers["dcd-server"] = dcd;
    lsp["servers"] = servers;
    merged["lsp"] = lsp;
    return merged;
}

private string findDscannerConfig(string projectRoot)
{
    foreach (name; ["dscanner.ini", ".dscanner.ini"])
    {
        auto p = buildPath(projectRoot, name);
        if (exists(p) && isFile(p))
            return p;
    }
    return null;
}

private SysTime manifestStamp(string projectRoot)
{
    SysTime latest = SysTime.min;
    foreach (name; ["dub.json", "dub.sdl", "dub.selections.json", "dscanner.ini", ".dscanner.ini"])
    {
        auto p = buildPath(projectRoot, name);
        if (exists(p) && isFile(p))
        {
            auto t = timeLastModified(p);
            if (t > latest)
                latest = t;
        }
    }
    return latest;
}

private bool projectConfigIsFresh(string projectRoot, string configPath)
{
    if (!exists(configPath) || !isFile(configPath))
        return false;
    try
    {
        auto data = parseJSON(stripBom(readText(configPath)));
        if (data.type != JSONType.object)
            return false;
        auto lsp = "lsp" in data;
        if (!lsp || lsp.type != JSONType.object)
            return false;
        auto servers = "servers" in *lsp;
        if (!servers || servers.type != JSONType.object)
            return false;
        auto dcd = "dcd-server" in *servers;
        if (!dcd || dcd.type != JSONType.object)
            return false;
        auto initOpts = "initializationOptions" in *dcd;
        if (!initOpts || initOpts.type != JSONType.object)
            return false;
        auto imp = "importPaths" in *initOpts;
        if (!imp || imp.type != JSONType.array || imp.array.length == 0)
            return false;
    }
    catch (Exception)
    {
        return false;
    }
    auto cfgTime = timeLastModified(configPath);
    auto mTime = manifestStamp(projectRoot);
    return mTime == SysTime.min || cfgTime >= mTime;
}

private bool setupProject(
    string targetDir,
    bool force,
    bool gitExclude,
    void function(string) log,
    out string summary,
    string compiler = "dmd",
    string dubConfig = null,
    bool skipRegistry = true,
    bool allowDubDescribe = false,
    string dubBuildType = null)
{
    auto projectRoot = findDubProjectRoot(targetDir);
    bool hasDub = exists(buildPath(projectRoot, "dub.json")) || exists(buildPath(projectRoot, "dub.sdl"));
    if (!hasDub && !hasDSources(projectRoot))
    {
        summary = "No D/DUB project detected.";
        return false;
    }

    bool excludedAdded = false;
    if (gitExclude)
        excludedAdded = ensureGitExcludeWinc(projectRoot);

    auto configPath = buildPath(projectRoot, ".winc", "config.json");
    if (!force && projectConfigIsFresh(projectRoot, configPath))
    {
        summary = excludedAdded
            ? ("Added .winc/ to .git/info/exclude for " ~ projectRoot)
            : ("Already configured: " ~ configPath);
        return excludedAdded;
    }

    JSONValue existing = parseJSON(`{}`);
    if (exists(configPath) && isFile(configPath))
    {
        try
        {
            existing = parseJSON(stripBom(readText(configPath)));
            if (existing.type != JSONType.object)
            {
                summary = "Refusing to overwrite non-object JSON in " ~ configPath;
                return false;
            }
        }
        catch (Exception e)
        {
            summary = "Failed to parse existing " ~ configPath ~ ": " ~ e.msg;
            return false;
        }
    }

    auto info = collectProjectInfo(projectRoot, allowDubDescribe, skipRegistry);
    auto importPaths = info.importPaths;
    bool debugAdded = ensureDebugRunJson(projectRoot, info, compiler, dubConfig, skipRegistry, dubBuildType);
    if (!importPaths.length && !hasDub)
    {
        summary = "No import paths discovered.";
        return debugAdded || excludedAdded;
    }

    auto dscannerExe = findOptionalTool("dscanner");
    auto dscannerIni = findDscannerConfig(projectRoot);
    auto dfmtExe = findOptionalTool("dfmt");

    auto managedCaches = dubCacheRootCandidates() ~ [buildNormalizedPath(buildPath(projectRoot, ".dub", "packages"))];
    auto merged = mergeWincProjectConfig(existing, importPaths, dscannerExe, dscannerIni, dfmtExe, managedCaches);
    bool cfgChanged = (merged.toString() != existing.toString()) || !exists(configPath);
    if (!cfgChanged)
    {
        if (debugAdded || excludedAdded)
        {
            string[] notes;
            if (debugAdded) notes ~= ".winc/run.json debug entry added";
            if (excludedAdded) notes ~= ".winc/ added to .git/info/exclude";
            summary = "Updated " ~ projectRoot ~ " (" ~ joinStrings(notes, ", ") ~ ").";
            log(summary);
            return true;
        }
        summary = "Up to date: " ~ configPath;
        return false;
    }

    auto text = merged.toPrettyString() ~ "\n";
    writeAtomic(configPath, cast(const(ubyte)[]) text, false);

    summary = "Configured " ~ configPath ~ " with " ~ importPaths.length.to!string ~ " import path(s)";
    if (dscannerExe.length)
        summary ~= ", dscanner";
    if (dfmtExe.length)
        summary ~= ", dfmt";
    if (debugAdded)
        summary ~= " (debug config added to .winc/run.json)";
    if (excludedAdded)
        summary ~= " (.winc/ added to .git/info/exclude)";
    summary ~= ". Restart DCD LSP to apply.";
    log(summary);
    return true;
}

private void dubInitProject(string targetDir, bool gitExclude, void function(string) log, string compiler = "dmd", string dubConfig = null, bool skipRegistry = true, string dubBuildType = null)
{
    auto dir = targetDir.absolutePath().buildNormalizedPath();
    if (!exists(dir))
        mkdirRecurse(dir);
    bool hasDub = exists(buildPath(dir, "dub.json")) || exists(buildPath(dir, "dub.sdl"));
    if (hasDub)
    {
        log("DUB manifest already exists in " ~ dir ~ "; configuring project instead.");
    }
    else
    {
        auto dubExe = whichExe("dub");
        if (!dubExe.length)
            throw new Exception("dub not found on PATH.");
        log("Initializing new DUB project in " ~ dir ~ "...");
        auto res = execute([dubExe, "init", "-n", "-t", "minimal", "-f", "json"], null, Config.none, size_t.max, dir);
        if (res.status != 0)
            throw new Exception("dub init failed: " ~ res.output.strip());
    }
    string summary;
    cast(void) setupProject(dir, true, gitExclude, log, summary, compiler, dubConfig, skipRegistry, true, dubBuildType);
    log(summary);
}

// ---------------------------------------------------------------------------
// Winc JSON-RPC code plugin daemon + live manifest watcher
// ---------------------------------------------------------------------------

private __gshared Mutex g_sendMutex;
private __gshared Mutex g_stateMutex;
private __gshared bool g_autoDownloadDcd = false;
private __gshared bool g_autoConfigureProject = true;
private __gshared bool g_autoGitExcludeWinc = true;
private __gshared string g_compiler = "dmd";
private __gshared bool g_skipRegistry = true;
private __gshared string g_dubConfig = "";
private __gshared string g_dubBuildType = "";
private __gshared bool g_installChecked = false;
private __gshared SysTime[string] g_watchedRoots;
private __gshared string[string] g_watchedRootPaths;
private shared bool g_exiting = false;
version (Windows)
{
    private __gshared HANDLE g_stdinHandle;
    private __gshared HANDLE g_stdoutHandle;
}

private bool rawWriteAll(int fd, const(ubyte)[] data)
{
    size_t sent = 0;
    while (sent < data.length)
    {
        auto remaining = data.length - sent;
        version (Windows)
        {
            DWORD chunk = remaining > uint.max ? uint.max : cast(DWORD) remaining;
            DWORD written = 0;
            if (!WriteFile(g_stdoutHandle, data.ptr + sent, chunk, &written, null) || written == 0)
                return false;
            sent += cast(size_t) written;
        }
        else
        {
            auto n = posixWrite(fd, data.ptr + sent, remaining);
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                return false;
            sent += cast(size_t) n;
        }
    }
    return true;
}

private int rawReadByte(int fd)
{
    ubyte[1] b;
    while (true)
    {
        version (Windows)
        {
            DWORD got = 0;
            if (!ReadFile(g_stdinHandle, b.ptr, 1, &got, null) || got == 0)
                return -1;
            return b[0];
        }
        else
        {
            auto n = posixRead(fd, b.ptr, 1);
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                return -1;
            return b[0];
        }
    }
}

private bool rawReadExact(int fd, ubyte[] buf)
{
    size_t got = 0;
    while (got < buf.length)
    {
        auto remaining = buf.length - got;
        version (Windows)
        {
            DWORD chunk = remaining > uint.max ? uint.max : cast(DWORD) remaining;
            DWORD n = 0;
            if (!ReadFile(g_stdinHandle, buf.ptr + got, chunk, &n, null) || n == 0)
                return false;
            got += cast(size_t) n;
        }
        else
        {
            auto n = posixRead(fd, buf.ptr + got, remaining);
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                return false;
            got += cast(size_t) n;
        }
    }
    return true;
}

private bool readRpcMessage(int fd, out JSONValue msg)
{
    char[] header;
    while (true)
    {
        int c = rawReadByte(fd);
        if (c < 0)
            return false;
        header ~= cast(char) c;
        if (header.length >= 4
            && header[$ - 4] == '\r' && header[$ - 3] == '\n'
            && header[$ - 2] == '\r' && header[$ - 1] == '\n')
            break;
        if (header.length > 16 * 1024)
            return false;
    }

    auto text = cast(string) header[0 .. $ - 4];
    size_t contentLength = 0;
    bool found = false;
    size_t start = 0;
    while (start <= text.length)
    {
        auto nl = text.indexOf('\n', start);
        auto line = (nl < 0 ? text[start .. $] : text[start .. nl]).stripRight("\r");
        auto colon = line.indexOf(':');
        if (colon >= 0 && line[0 .. colon].strip().toLower() == "content-length")
        {
            try
            {
                auto parsed = line[colon + 1 .. $].strip().to!size_t;
                if (parsed > 64 * 1024 * 1024)
                    return false;
                contentLength = parsed;
                found = true;
            }
            catch (Exception)
            {
                return false;
            }
        }
        if (nl < 0)
            break;
        start = cast(size_t) nl + 1;
    }
    if (!found)
        return false;

    auto bodyBuf = new ubyte[contentLength];
    if (!rawReadExact(fd, bodyBuf))
        return false;
    msg = parseJSON(cast(string) bodyBuf);
    return true;
}

private void sendRpc(string method, JSONValue params)
{
    JSONValue envelope = parseJSON(`{"jsonrpc":"2.0"}`);
    envelope["method"] = JSONValue(method);
    envelope["params"] = params;
    auto bodyText = envelope.toString();
    auto frame = "Content-Length: " ~ bodyText.length.to!string ~ "\r\n\r\n" ~ bodyText;
    synchronized (g_sendMutex)
        cast(void) rawWriteAll(stdout.fileno, cast(const(ubyte)[]) frame);
}

private void notify(string message, string level = "info")
{
    JSONValue p = parseJSON(`{}`);
    p["message"] = JSONValue(message);
    p["level"] = JSONValue(level);
    sendRpc("winc/notify", p);
}

private void updateSettings(JSONValue settings)
{
    if (settings.type != JSONType.object)
        return;
    synchronized (g_stateMutex)
    {
        if ("autoDownloadDcd" in settings && (settings["autoDownloadDcd"].type == JSONType.true_ || settings["autoDownloadDcd"].type == JSONType.false_))
            g_autoDownloadDcd = settings["autoDownloadDcd"].boolean;
        if ("autoConfigureProject" in settings && (settings["autoConfigureProject"].type == JSONType.true_ || settings["autoConfigureProject"].type == JSONType.false_))
            g_autoConfigureProject = settings["autoConfigureProject"].boolean;
        if ("autoGitExcludeWinc" in settings && (settings["autoGitExcludeWinc"].type == JSONType.true_ || settings["autoGitExcludeWinc"].type == JSONType.false_))
            g_autoGitExcludeWinc = settings["autoGitExcludeWinc"].boolean;
        if ("compiler" in settings && settings["compiler"].type == JSONType.string && settings["compiler"].str.strip().length)
            g_compiler = settings["compiler"].str.strip();
        if ("skipRegistry" in settings && (settings["skipRegistry"].type == JSONType.true_ || settings["skipRegistry"].type == JSONType.false_))
            g_skipRegistry = settings["skipRegistry"].boolean;
        if ("dubConfiguration" in settings && settings["dubConfiguration"].type == JSONType.string)
            g_dubConfig = settings["dubConfiguration"].str.strip();
        if ("dubBuildType" in settings && settings["dubBuildType"].type == JSONType.string)
            g_dubBuildType = settings["dubBuildType"].str.strip();
    }
}

private string extractLocalPath(JSONValue obj)
{
    if (obj.type != JSONType.object)
        return null;
    if ("remote" in obj && obj["remote"].type != JSONType.null_)
        return null;
    if ("path" !in obj || obj["path"].type != JSONType.string)
        return null;
    auto p = obj["path"].str;
    return (p.length && isAbsolute(p)) ? p : null;
}

private void runBootstrap(string target, bool triggerInstall)
{
    bool doInstall = false;
    bool doConfigure = false;
    bool doGitExclude = false;
    string compiler;
    string dubConfig;
    string dubBuildType;
    bool skipRegistry = true;
    string root;
    bool skipExternal = false;
    string[] extRoots;
    if (target.length)
    {
        extRoots = externalReadOnlyRoots();
        skipExternal = isPathWithinAnyRoot(target, extRoots);
    }

    synchronized (g_stateMutex)
    {
        if (triggerInstall && g_autoDownloadDcd && !g_installChecked)
        {
            g_installChecked = true;
            doInstall = true;
        }
        doGitExclude = g_autoGitExcludeWinc;
        compiler = g_compiler;
        dubConfig = g_dubConfig;
        dubBuildType = g_dubBuildType;
        skipRegistry = g_skipRegistry;
        if (target.length && g_autoConfigureProject && !skipExternal)
        {
            root = findDubProjectRoot(target);
            if (!isPathWithinAnyRoot(root, extRoots))
            {
                auto k = normKey(root);
                if (k !in g_watchedRoots)
                {
                    g_watchedRoots[k] = manifestStamp(root);
                    g_watchedRootPaths[k] = root;
                    doConfigure = true;
                }
            }
        }
    }

    if (doInstall && !findDcdServer().length)
    {
        try
        {
            string serverPath;
            if (installDcd(false, (string) {}, serverPath))
                notify("DCD LSP installed to " ~ serverPath.dirName);
        }
        catch (Exception e)
        {
            notify("Failed to install DCD LSP: " ~ e.msg, "error");
        }
    }

    if (doConfigure && root.length)
    {
        try
        {
            string summary;
            if (setupProject(root, false, doGitExclude, (string) {}, summary, compiler, dubConfig, skipRegistry, false, dubBuildType))
                notify(summary);
        }
        catch (Exception e)
        {
            notify("Failed to configure D project: " ~ e.msg, "error");
        }
    }
}

private void scheduleBootstrap(string target, bool triggerInstall)
{
    auto t = new Thread(() {
        runBootstrap(target, triggerInstall);
    });
    t.isDaemon = true;
    t.start();
}

private void manifestWatcherLoop()
{
    while (!atomicLoad(g_exiting))
    {
        Thread.sleep(dur!"msecs"(1500));
        if (atomicLoad(g_exiting))
            break;

        string[] changedRoots;
        bool doGitExclude = false;
        string compiler;
        string dubConfig;
        string dubBuildType;
        bool skipRegistry = true;
        synchronized (g_stateMutex)
        {
            if (!g_autoConfigureProject)
                continue;
            doGitExclude = g_autoGitExcludeWinc;
            compiler = g_compiler;
            dubConfig = g_dubConfig;
            dubBuildType = g_dubBuildType;
            skipRegistry = g_skipRegistry;
            foreach (k, ref lastStamp; g_watchedRoots)
            {
                auto root = g_watchedRootPaths[k];
                auto nowStamp = manifestStamp(root);
                if (nowStamp > lastStamp)
                {
                    lastStamp = nowStamp;
                    changedRoots ~= root;
                }
            }
        }

        foreach (root; changedRoots)
        {
            try
            {
                string summary;
                if (setupProject(root, true, doGitExclude, (string) {}, summary, compiler, dubConfig, skipRegistry, false, dubBuildType))
                    notify(summary);
            }
            catch (Exception e)
            {
                notify("Failed to refresh D project config: " ~ e.msg, "error");
            }
        }
    }
}

private int runDaemon()
{
    version (Windows)
    {
        g_stdinHandle = GetStdHandle(STD_INPUT_HANDLE);
        g_stdoutHandle = GetStdHandle(STD_OUTPUT_HANDLE);
    }

    g_sendMutex = new Mutex();
    g_stateMutex = new Mutex();

    auto watcher = new Thread(&manifestWatcherLoop);
    watcher.isDaemon = true;
    watcher.start();

    int inFd = stdin.fileno;
    JSONValue msg;
    while (readRpcMessage(inFd, msg))
    {
        if (msg.type != JSONType.object || "method" !in msg || msg["method"].type != JSONType.string)
            continue;
        auto method = msg["method"].str;
        JSONValue params = ("params" in msg) ? msg["params"] : parseJSON(`{}`);

        if (method == "winc/initialize")
        {
            if (params.type == JSONType.object && "settings" in params)
                updateSettings(params["settings"]);
            auto wsPath = (params.type == JSONType.object && "workspace" in params)
                ? extractLocalPath(params["workspace"])
                : null;
            scheduleBootstrap(wsPath, true);
        }
        else if (method == "winc/settingsChanged")
        {
            if (params.type == JSONType.object && "settings" in params)
                updateSettings(params["settings"]);
        }
        else if (method == "winc/workspaceChanged")
        {
            auto wsPath = extractLocalPath(params);
            if (wsPath.length)
                scheduleBootstrap(wsPath, false);
        }
        else if (method == "winc/documentOpened")
        {
            auto docPath = extractLocalPath(params);
            if (docPath.length)
                scheduleBootstrap(docPath, true);
        }
        else if (method == "winc/exit")
        {
            atomicStore(g_exiting, true);
            return 0;
        }
    }

    atomicStore(g_exiting, true);
    return 0;
}

// ---------------------------------------------------------------------------
// Self-test & CLI
// ---------------------------------------------------------------------------

private int runSelfTest()
{
    auto dcdAssets = parseJSON(`[
        {"name":"dcd-v0.19.6-windows-x86_64.zip","browser_download_url":"https://e/w.zip"},
        {"name":"dcd-v0.19.6-linux-x86_64.tar.gz","browser_download_url":"https://e/l.tar.gz"},
        {"name":"dcd-v0.19.6-linux-aarch64.tar.gz","browser_download_url":"https://e/la.tar.gz"},
        {"name":"dcd-v0.19.6-osx-x86_64.tar.gz","browser_download_url":"https://e/m.tar.gz"},
        {"name":"dcd-v0.19.6-osx-aarch64.tar.gz","browser_download_url":"https://e/ma.tar.gz"}
    ]`);
    assert(selectReleaseAsset(dcdAssets, "windows", "x86_64", "dcd")["name"].str == "dcd-v0.19.6-windows-x86_64.zip");
    assert(selectReleaseAsset(dcdAssets, "linux", "x86_64", "dcd")["name"].str == "dcd-v0.19.6-linux-x86_64.tar.gz");
    assert(selectReleaseAsset(dcdAssets, "linux", "aarch64", "dcd")["name"].str == "dcd-v0.19.6-linux-aarch64.tar.gz");
    assert(selectReleaseAsset(dcdAssets, "darwin", "arm64", "dcd")["name"].str == "dcd-v0.19.6-osx-aarch64.tar.gz");
    assert(selectReleaseAsset(dcdAssets, "darwin", "x86_64", "dcd")["name"].str == "dcd-v0.19.6-osx-x86_64.tar.gz");
    assert(selectReleaseAsset(dcdAssets, "windows", "arm64", "dcd")["name"].str == "dcd-v0.19.6-windows-x86_64.zip");
    assert(selectReleaseAsset(dcdAssets, "freebsd", "riscv64", "dcd").type == JSONType.null_);

    auto servedAssets = parseJSON(`[
        {"name":"serve-d_0.9.1-windows-x86_64.zip","browser_download_url":"https://e/sw.zip"},
        {"name":"serve-d_0.9.1-linux-x86_64.tar.gz","browser_download_url":"https://e/sl.tar.gz"},
        {"name":"serve-d_0.9.1-osx-arm64.tar.gz","browser_download_url":"https://e/sa.tar.gz"}
    ]`);
    assert(selectReleaseAsset(servedAssets, "windows", "x86_64", "serve-d")["name"].str == "serve-d_0.9.1-windows-x86_64.zip");
    assert(selectReleaseAsset(servedAssets, "darwin", "aarch64", "serve-d")["name"].str == "serve-d_0.9.1-osx-arm64.tar.gz");
    assert(selectReleaseAsset(servedAssets, "linux", "x86_64", "serve-d")["name"].str == "serve-d_0.9.1-linux-x86_64.tar.gz");

    auto existing = parseJSON(`{
        "editor":{"tabSize":4},
        "lsp":{"servers":{"dcd-server":{"initializationOptions":{"autoModuleDeclaration":false,"moduleBlacklist":["foo/internal"]}}}}
    }`);
    auto merged = mergeWincProjectConfig(existing, ["/a/source", "/b/src"], "/bin/dscanner", null, "/bin/dfmt");
    assert(merged["editor"]["tabSize"].integer == 4);
    auto initOpts = merged["lsp"]["servers"]["dcd-server"]["initializationOptions"];
    assert(initOpts["autoModuleDeclaration"].type == JSONType.false_);
    assert(initOpts["moduleBlacklist"].array[0].str == "foo/internal");
    assert(initOpts["importPaths"].array.length == 2);
    assert(initOpts["dscanner"]["executable"].str == "/bin/dscanner");
    assert(initOpts["dfmt"]["executable"].str == "/bin/dfmt");

    // Verify user-configured importPaths, disabled tools, and custom tool paths are preserved.
    auto userCfg = parseJSON(`{
        "lsp":{"servers":{"dcd-server":{"initializationOptions":{
            "importPaths":["/user/custom"],
            "dscanner":{"enabled":false},
            "dfmt":{"enabled":false}
        }}}}
    }`);
    auto preserved = mergeWincProjectConfig(userCfg, ["/a/source", "/user/custom", "/b/src"], "/bin/dscanner", "/proj/dscanner.ini", "/bin/dfmt");
    auto pInit = preserved["lsp"]["servers"]["dcd-server"]["initializationOptions"];
    assert(pInit["importPaths"].array.length == 3);
    assert(pInit["importPaths"].array[0].str == "/user/custom");
    assert(pInit["importPaths"].array[1].str == "/a/source");
    assert(pInit["importPaths"].array[2].str == "/b/src");
    assert(pInit["dscanner"]["enabled"].type == JSONType.false_);
    assert("executable" !in pInit["dscanner"]);
    assert(pInit["dfmt"]["enabled"].type == JSONType.false_);
    assert("executable" !in pInit["dfmt"]);

    auto customToolCfg = parseJSON(`{
        "lsp":{"servers":{"dcd-server":{"initializationOptions":{
            "dscanner":{"executable":"/my/dscanner","configFile":"/my/dscanner.ini"},
            "dfmt":{"executable":"/my/dfmt"}
        }}}}
    }`);
    auto keptTools = mergeWincProjectConfig(customToolCfg, ["/a/source"], "/bin/dscanner", "/proj/dscanner.ini", "/bin/dfmt");
    auto kInit = keptTools["lsp"]["servers"]["dcd-server"]["initializationOptions"];
    assert(kInit["dscanner"]["executable"].str == "/my/dscanner");
    assert(kInit["dscanner"]["configFile"].str == "/my/dscanner.ini");
    assert(kInit["dfmt"]["executable"].str == "/my/dfmt");

    auto tmp = makeTempDir("winc-dlang-selftest-");
    scope (exit)
        rmdirQuiet(tmp);
    auto srcDir = buildPath(tmp, "source");
    mkdirRecurse(srcDir);
    auto dubJson = buildPath(tmp, "dub.json");
    write(dubJson, `{"name":"demo","sourcePaths":["source"],"preGenerateCommands":["echo PWNED > pwned.txt"]}`);
    auto autoInfo = collectProjectInfo(tmp, false, true);
    assert(!exists(buildPath(tmp, "pwned.txt")));
    assert(autoInfo.importPaths.canFind(buildNormalizedPath(srcDir)));
    auto desc = parseJSON(`{"packages":[{"path":"` ~ replaceAllStr(tmp, `\`, `\\`) ~ `","importPaths":["source","missing"]}]}`);
    assert(extractImportPathsFromDubDescribe(desc) == [buildNormalizedPath(srcDir)]);

    auto cfg = buildPath(tmp, ".winc", "config.json");
    assert(!projectConfigIsFresh(tmp, cfg));
    mkdirRecurse(cfg.dirName);
    write(cfg, merged.toPrettyString() ~ "\n");
    assert(projectConfigIsFresh(tmp, cfg));

    // Broken JSON must never be overwritten.
    write(cfg, "{broken json");
    string summary;
    assert(!setupProject(tmp, true, false, (string) {}, summary));
    assert(summary.indexOf("Failed to parse") >= 0);
    assert(readText(cfg) == "{broken json");

    // DMD sc.ini parsing expands %@P% cleanly.
    auto phobos = buildPath(tmp, "src", "phobos");
    auto druntime = buildPath(tmp, "src", "druntime", "import");
    auto binDir = buildPath(tmp, "windows", "bin64");
    mkdirRecurse(phobos);
    mkdirRecurse(druntime);
    mkdirRecurse(binDir);
    auto scIni = buildPath(binDir, "sc.ini");
    write(scIni, "[Version]\nversion=7.51\n[Environment]\nDFLAGS=\"-I%@P%/../../src/phobos\" \"-I%@P%/../../src/druntime/import\"\n");
    auto parsed = parseDmdConfImports(scIni);
    assert(parsed == [buildNormalizedPath(phobos), buildNormalizedPath(druntime)], parsed.to!string);

    // Git info/exclude idempotency.
    auto gitInfo = buildPath(tmp, ".git", "info");
    mkdirRecurse(gitInfo);
    write(buildPath(tmp, ".git", "HEAD"), "ref: refs/heads/main\n");
    assert(ensureGitExcludeWinc(tmp));
    assert(!ensureGitExcludeWinc(tmp));
    assert(readText(buildPath(gitInfo, "exclude")).canFind(".winc/"));

    // dscanner config discovery: absent -> null, .dscanner.ini found, dscanner.ini preferred.
    assert(findDscannerConfig(tmp) is null);
    auto dotIni = buildPath(tmp, ".dscanner.ini");
    write(dotIni, "[analysis.config.StaticAnalysisConfig]\n");
    assert(findDscannerConfig(tmp) == dotIni);
    auto plainIni = buildPath(tmp, "dscanner.ini");
    write(plainIni, "[analysis.config.StaticAnalysisConfig]\n");
    assert(findDscannerConfig(tmp) == plainIni);

    // Windows file:// URI normalization for DCD v0.19.6 (both raw and std.json-escaped slashes).
    assert(
        fixWindowsFileUris(`{"uri":"file://C%3A%5CUsers%5Cdev%5Cmyproj%5Csource%5Cmyproj%5Cinspector.d"}`)
        == `{"uri":"file:///C:/Users/dev/myproj/source/myproj/inspector.d"}`
    );
    assert(
        fixWindowsFileUris(`{"uri":"file:\/\/C%3A%5CUsers%5Cdev%5Cmyproj%5Csource%5Cmyproj%5Cinspector.d"}`)
        == `{"uri":"file:///C:/Users/dev/myproj/source/myproj/inspector.d"}`
    );
    assert(
        fixWindowsFileUris(`{"uri":"file:///C:/foo/bar.d"}`)
        == `{"uri":"file:///C:/foo/bar.d"}`
    );
    assert(
        fixWindowsFileUris(`{"uri":"file://c%3a%5cMy%20Proj%5capp.d"}`)
        == `{"uri":"file:///C:/My%20Proj/app.d"}`
    );
    assert(
        fixWindowsFileUris(`{"text":"auto s = \"file://C:/keep\";"}`)
        == `{"text":"auto s = \"file://C:/keep\";"}`
    );

    // Outbound host -> DCD URI rewrite (prevents handlers.d leading '/C:/...' bug).
    assert(
        toDcdWindowsFileUris(`{"uri":"file:///C:/Users/a/app.d"}`)
        == `{"uri":"file://C:/Users/a/app.d"}`
    );
    assert(
        toDcdWindowsFileUris(`{"uri":"file:///c%3A/foo/bar.d"}`)
        == `{"uri":"file://c:/foo/bar.d"}`
    );
    assert(
        toDcdWindowsFileUris(`{"uri":"file:\/\/\/C:\/foo\/bar.d"}`)
        == `{"uri":"file://C:/foo/bar.d"}`
    );
    assert(
        toDcdWindowsFileUris(`{"text":"auto s = \"file:///C:/keep\";"}`)
        == `{"text":"auto s = \"file:///C:/keep\";"}`
    );

    // False-positive stdlib popup detection.
    assert(isStdlibMissingPopup(`{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":2,"message":"DCD could not locate the D standard library (Phobos/druntime)."}}`));
    assert(isStdlibMissingPopup(`{"jsonrpc":"2.0","method":"window\/showMessage","params":{"type":2,"message":"DCD could not locate the D standard library (Phobos\/druntime)."}}`));
    assert(!isStdlibMissingPopup(`{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":3,"message":"Hello"}}`));

    // .winc/run.json generation for executable DUB projects, skipped for libraries, preserves user config.
    DubProjectInfo libInfo;
    libInfo.packageName = "mylib";
    libInfo.targetType = "library";
    libInfo.targetName = "mylib";
    assert(!ensureDebugRunJson(tmp, libInfo));

    DubProjectInfo exeInfo;
    exeInfo.packageName = "demo";
    exeInfo.targetType = "executable";
    exeInfo.targetPath = "bin";
    exeInfo.targetName = "demo";
    exeInfo.workingDirectory = "bin";
    assert(ensureDebugRunJson(tmp, exeInfo));
    auto runJson = parseJSON(readText(buildPath(tmp, ".winc", "run.json")));
    assert(runJson["debug"].array.length == 1);
    assert(runJson["debug"].array[0]["type"].str == "lldb");
    assert(runJson["debug"].array[0]["program"].str == "bin/demo" ~ EXE_SUFFIX);
    assert(runJson["debug"].array[0]["cwd"].str == "bin");
    // Must not overwrite existing user debug config.
    assert(!ensureDebugRunJson(tmp, exeInfo));

    // Compiler / config / skipRegistry propagation in .winc/run.json.
    auto runJsonPath = buildPath(tmp, ".winc", "run.json");
    remove(runJsonPath);
    assert(ensureDebugRunJson(tmp, exeInfo, "ldc2", "app-debug", true));
    auto customRun = parseJSON(readText(runJsonPath));
    assert(customRun["debug"].array[0]["build"].str == "dub build --compiler=ldc2 --config=app-debug --skip-registry=all");
    assert(buildDubCommandLine("build", "ldc2", "my config", true) == `dub build --compiler=ldc2 --config="my config" --skip-registry=all`);

    // Windows network / UNC / NT / device path rejection.
    string[] badNetPaths = [
        `\\attacker\share`,
        `//attacker/share`,
        `\/attacker/share`,
        `/\attacker\share`,
        `\\?\UNC\attacker\share`,
        `//?/UNC/attacker/share`,
        `\??\UNC\attacker\share`,
        `/??/UNC/attacker/share`,
        `\\.\pipe\test`,
        `\??\C:\Windows`,
    ];
    foreach (bad; badNetPaths)
    {
        assert(isWindowsNetworkOrDevicePath(bad), bad);
        assert(resolveSafeManifestPath(tmp, bad, [tmp]) is null, bad);
    }
    assert(isWindowsDeviceOrNtPath(`\\?\UNC\attacker\share`));
    assert(isWindowsDeviceOrNtPath(`\??\C:\Windows`));
    assert(isWindowsDeviceOrNtPath(`\\.\pipe\test`));
    assert(!isWindowsNetworkOrDevicePath(`source`));

    // UNC project root allows paths inside itself, rejects sibling shares and traversal.
    auto uncRoot = `\\nas\team\proj`;
    assert(resolveSafeManifestPath(uncRoot, `source`, [uncRoot]) == `\\nas\team\proj\source`);
    assert(resolveSafeManifestPath(uncRoot, `\\nas\team\proj\source`, [uncRoot]) == `\\nas\team\proj\source`);
    assert(resolveSafeManifestPath(uncRoot, `//nas/team/proj/source`, [uncRoot]) == `\\nas\team\proj\source`);
    assert(resolveSafeManifestPath(uncRoot, `\\nas\team\proj2\source`, [uncRoot]) is null);
    assert(resolveSafeManifestPath(uncRoot, `\\evil\share`, [uncRoot]) is null);
    assert(resolveSafeManifestPath(uncRoot, `..\other\source`, [uncRoot]) is null);

    // Local relative paths including sibling dirs remain valid.
    assert(resolveSafeManifestPath(tmp, "source", [tmp]) == buildNormalizedPath(srcDir));
    assert(resolveSafeManifestPath(tmp, "../sibling", [tmp]).length > 0);

    // dub.selections.json segment validation.
    assert(isSafeDubPathSegment("bindbc-allegro5"));
    assert(isSafeDubPathSegment("1.2.3+beta.1"));
    assert(isSafeDubPathSegment("~master"));
    foreach (badSeg; [`\\host\share`, `//host/share`, `\??\UNC\a\b`, `../x`, `..`, `.`, `a:b`, `a*b`, `a?b`, ""])
        assert(!isSafeDubPathSegment(badSeg), badSeg);

    // Malicious dub.json and dub.selections.json must yield only valid local paths.
    auto secProj = buildPath(tmp, "sec-proj");
    auto secSrc = buildPath(secProj, "source");
    mkdirRecurse(secSrc);
    write(buildPath(secProj, "dub.json"), `{
        "name": "sec",
        "importPaths": ["source", "\\\\127.0.0.1\\bad", "//127.0.0.1/bad", "\\\\?\\UNC\\127.0.0.1\\bad", "\\??\\UNC\\127.0.0.1\\bad"]
    }`);
    write(buildPath(secProj, "dub.selections.json"), `{
        "fileVersion": 1,
        "versions": {
            "ext": {"path": "\\\\127.0.0.1\\bad"},
            "\\\\127.0.0.1\\bad": "1.0.0",
            "foo": "//127.0.0.1/bad"
        }
    }`);
    auto secPaths = fallbackImportPaths(secProj);
    assert(secPaths == [buildNormalizedPath(secSrc)], secPaths.to!string);

    // .git file validation: reject network gitdir and non-git directories lacking HEAD.
    auto gitFileProj = buildPath(tmp, "git-file-proj");
    mkdirRecurse(gitFileProj);
    write(buildPath(gitFileProj, ".git"), "gitdir: \\\\127.0.0.1\\bad\n");
    assert(!ensureGitExcludeWinc(gitFileProj));
    auto fakeGitDir = buildPath(tmp, "not-a-git-dir");
    mkdirRecurse(fakeGitDir);
    write(buildPath(gitFileProj, ".git"), "gitdir: " ~ fakeGitDir ~ "\n");
    assert(!ensureGitExcludeWinc(gitFileProj));
    assert(!exists(buildPath(fakeGitDir, "info", "exclude")));

    // ensureDebugRunJson rejects unsafe targetPath, workingDirectory, and targetName.
    DubProjectInfo badExe = exeInfo;
    badExe.targetPath = `\\evil\share`;
    assert(!ensureDebugRunJson(secProj, badExe));
    badExe = exeInfo;
    badExe.targetPath = `../../outside`;
    assert(!ensureDebugRunJson(secProj, badExe));
    badExe = exeInfo;
    badExe.targetPath = `C:\Windows\System32`;
    assert(!ensureDebugRunJson(secProj, badExe));
    badExe = exeInfo;
    badExe.workingDirectory = `\\evil\share`;
    assert(!ensureDebugRunJson(secProj, badExe));
    badExe = exeInfo;
    badExe.targetName = `../evil`;
    assert(!ensureDebugRunJson(secProj, badExe));

    // extractDubCachePkgVer covers modern and legacy DUB cache layouts.
    auto fakeCache = buildNormalizedPath(buildPath(tmp, "dub-cache"));
    string parsedPkg;
    string parsedVer;
    assert(extractDubCachePkgVer(buildPath(fakeCache, "vibe-d", "0.9.6", "vibe-d", "http", "source"), [fakeCache], parsedPkg, parsedVer));
    assert(parsedPkg == "vibe-d" && parsedVer == "0.9.6");
    assert(extractDubCachePkgVer(buildPath(fakeCache, "bindbc-allegro5", "2.0.0", "bindbc-allegro5", "source"), [fakeCache], parsedPkg, parsedVer));
    assert(parsedPkg == "bindbc-allegro5" && parsedVer == "2.0.0");
    assert(extractDubCachePkgVer(buildPath(fakeCache, "foo", "~master", "source"), [fakeCache], parsedPkg, parsedVer));
    assert(parsedPkg == "foo" && parsedVer == "~master");
    assert(extractDubCachePkgVer(buildPath(fakeCache, "vibe-d-0.9.6", "vibe-d", "http", "source"), [fakeCache], parsedPkg, parsedVer));
    assert(parsedPkg == "vibe-d" && parsedVer == "0.9.6");
    assert(extractDubCachePkgVer(buildPath(fakeCache, "sdl-2-1.0.0", "source"), [fakeCache], parsedPkg, parsedVer));
    assert(parsedPkg == "sdl-2" && parsedVer == "1.0.0");
    assert(extractDubCachePkgVer(buildPath(fakeCache, "foo-~master", "source"), [fakeCache], parsedPkg, parsedVer));
    assert(parsedPkg == "foo" && parsedVer == "~master");
    assert(!extractDubCachePkgVer("/user/custom", [fakeCache], parsedPkg, parsedVer));

    // mergeWincProjectConfig keeps subpackage paths of the active version and unfound packages,
    // while pruning outdated versions of packages that were discovered again.
    auto vibeOldRoot = buildNormalizedPath(buildPath(fakeCache, "vibe-d", "0.9.6", "vibe-d", "source"));
    auto vibeOldHttp = buildNormalizedPath(buildPath(fakeCache, "vibe-d", "0.9.6", "vibe-d", "http", "source"));
    auto vibeNewRoot = buildNormalizedPath(buildPath(fakeCache, "vibe-d", "0.9.7", "vibe-d", "source"));
    auto onlySubpkg = buildNormalizedPath(buildPath(fakeCache, "only-subpkg", "1.0.0", "only-subpkg", "sub", "source"));
    auto legacyOld = buildNormalizedPath(buildPath(fakeCache, "foo-1.0.0", "foo", "source"));
    auto modernNew = buildNormalizedPath(buildPath(fakeCache, "foo", "2.0.0", "foo", "source"));

    // Same version refresh keeps vibe-d:http subpackage path and only-subpkg.
    auto sameVerCfg = parseJSON(`{"lsp":{"servers":{"dcd-server":{"initializationOptions":{"importPaths":[`
        ~ JSONValue(vibeOldRoot).toString() ~ `,`
        ~ JSONValue(vibeOldHttp).toString() ~ `,`
        ~ JSONValue(onlySubpkg).toString() ~ `,"/user/custom"]}}}}}`);
    auto keptSubpkg = mergeWincProjectConfig(sameVerCfg, [vibeOldRoot], null, null, null, [fakeCache]);
    auto keptSubpkgPaths = keptSubpkg["lsp"]["servers"]["dcd-server"]["initializationOptions"]["importPaths"].array;
    assert(keptSubpkgPaths.length == 4);
    assert(keptSubpkgPaths[0].str == vibeOldRoot);
    assert(keptSubpkgPaths[1].str == vibeOldHttp);
    assert(keptSubpkgPaths[2].str == onlySubpkg);
    assert(keptSubpkgPaths[3].str == "/user/custom");

    // Upgrading vibe-d drops both 0.9.6 root & subpackage paths; upgrading foo drops legacy foo-1.0.0.
    auto upgradeCfg = parseJSON(`{"lsp":{"servers":{"dcd-server":{"initializationOptions":{"importPaths":[`
        ~ JSONValue(vibeOldRoot).toString() ~ `,`
        ~ JSONValue(vibeOldHttp).toString() ~ `,`
        ~ JSONValue(legacyOld).toString() ~ `,`
        ~ JSONValue(onlySubpkg).toString() ~ `,"/user/custom"]}}}}}`);
    auto upgraded = mergeWincProjectConfig(upgradeCfg, [vibeNewRoot, modernNew], null, null, null, [fakeCache]);
    auto upgradedPaths = upgraded["lsp"]["servers"]["dcd-server"]["initializationOptions"]["importPaths"].array;
    assert(upgradedPaths.length == 4);
    assert(upgradedPaths[0].str == onlySubpkg);
    assert(upgradedPaths[1].str == "/user/custom");
    assert(upgradedPaths[2].str == vibeNewRoot);
    assert(upgradedPaths[3].str == modernNew);

    // setupProject must not write dcd-stdlib.txt into ~/.local/bin.
    auto origHome = environment.get("HOME", null);
    auto origProfile = environment.get("USERPROFILE", null);
    auto fakeHome = buildPath(tmp, "fake-home");
    mkdirRecurse(fakeHome);
    environment["HOME"] = fakeHome;
    version (Windows)
        environment["USERPROFILE"] = fakeHome;
    scope (exit)
    {
        if (origHome !is null)
            environment["HOME"] = origHome;
        if (origProfile !is null)
            environment["USERPROFILE"] = origProfile;
    }
    string setupSum;
    assert(setupProject(secProj, true, false, (string) {}, setupSum));
    assert(!exists(buildPath(fakeHome, ".local", "bin", "dcd-stdlib.txt")));

    // resolveSmartRunProjectRoot prefers workspace project when an external/stdlib tab is active.
    auto appProj = buildPath(tmp, "app-proj");
    auto appSrc = buildPath(appProj, "source");
    mkdirRecurse(appSrc);
    write(buildPath(appProj, "dub.json"), `{"name":"app","targetType":"executable"}`);
    auto appFile = buildPath(appSrc, "app.d");
    write(appFile, "void main() {}\n");

    auto fakeDruntime = buildPath(tmp, "fake-druntime");
    auto fakeDruntimeCore = buildPath(fakeDruntime, "import", "core");
    mkdirRecurse(fakeDruntimeCore);
    write(buildPath(fakeDruntime, "dub.sdl"), `name "druntime"`);
    auto druntimeFile = buildPath(fakeDruntimeCore, "time.d");
    write(druntimeFile, "module core.time;\n");

    auto depProj = buildPath(tmp, "dep-proj");
    auto depSrc = buildPath(depProj, "source");
    mkdirRecurse(depSrc);
    write(buildPath(depProj, "dub.json"), `{"name":"dep","targetType":"library"}`);
    auto depFile = buildPath(depSrc, "dep.d");
    write(depFile, "module dep;\n");

    auto standaloneDir = makeTempDir("winc-dlang-standalone-");
    scope (exit)
        rmdirQuiet(standaloneDir);
    auto standaloneFile = buildPath(standaloneDir, "standalone.d");
    write(standaloneFile, "void main() {}\n");

    assert(resolveSmartRunProjectRoot(druntimeFile, appProj, [fakeDruntime]) == buildNormalizedPath(appProj));
    assert(resolveSmartRunProjectRoot(depFile, appProj, [fakeDruntime]) == buildNormalizedPath(appProj));
    assert(resolveSmartRunProjectRoot(appFile, appProj, [fakeDruntime]) == buildNormalizedPath(appProj));
    assert(resolveSmartRunProjectRoot(druntimeFile, "", [fakeDruntime]) is null);
    assert(resolveSmartRunProjectRoot(standaloneFile, "", [fakeDruntime]) is null);

    // dub.sdl static parser handles comments, backticks, attributes, configurations, and subPackages.
    auto sdlMeta = parseDubSdl(`
        // Line comment
        # Hash comment
        -- Lua/SQL style comment
        /* Multi-line
           comment */
        name "my_sdl_app"; importPaths "custom_imp" ` ~ "`extra_imp`" ~ ` platform="windows"
        sourcePaths "src"
        importPaths "\\\\127.0.0.1\\bad" "\??\UNC\127.0.0.1\bad"
        configuration "app" {
            targetType "executable"
            targetPath "bin"
            targetName "my_sdl_bin"
            workingDirectory "bin"
        }
        configuration "other" {
            targetType "library"
            targetName "wrong_bin"
        }
        subPackage {
            name "inner"
            targetType "library"
            importPaths "sub_imp"
        }
    `);
    assert(sdlMeta.packageName == "my_sdl_app", sdlMeta.packageName);
    assert(sdlMeta.targetType == "executable", sdlMeta.targetType);
    assert(sdlMeta.targetPath == "bin", sdlMeta.targetPath);
    assert(sdlMeta.targetName == "my_sdl_bin", sdlMeta.targetName);
    assert(sdlMeta.workingDirectory == "bin", sdlMeta.workingDirectory);
    assert(sdlMeta.importPaths.canFind("custom_imp"));
    assert(sdlMeta.importPaths.canFind("extra_imp"));
    assert(!sdlMeta.importPaths.canFind("windows"));
    assert(!sdlMeta.importPaths.canFind("sub_imp"));
    assert(sdlMeta.sourcePaths == ["src"]);

    // End-to-end dub.sdl project info, network path rejection, and .winc/run.json generation.
    auto sdlProj = buildPath(tmp, "sdl-proj");
    auto sdlImp = buildPath(sdlProj, "custom_imp");
    auto sdlSrc = buildPath(sdlProj, "src");
    mkdirRecurse(sdlImp);
    mkdirRecurse(sdlSrc);
    write(buildPath(sdlProj, "dub.sdl"), `
        name "sdl_demo"
        importPaths "custom_imp" "\\\\127.0.0.1\\bad" "\??\UNC\127.0.0.1\bad"
        sourcePaths "src"
        configuration "default" {
            targetType "executable"
            targetPath "out"
            targetName "sdl_demo_bin"
        }
    `);
    auto sdlInfo = collectProjectInfo(sdlProj, false, true);
    assert(sdlInfo.packageName == "sdl_demo");
    assert(sdlInfo.targetType == "executable");
    assert(sdlInfo.targetPath == "out");
    assert(sdlInfo.targetName == "sdl_demo_bin");
    assert(sdlInfo.importPaths.canFind(buildNormalizedPath(sdlImp)));
    assert(sdlInfo.importPaths.canFind(buildNormalizedPath(sdlSrc)));
    assert(ensureDebugRunJson(sdlProj, sdlInfo, "ldc2", "default", true, "release"));
    auto sdlRun = parseJSON(readText(buildPath(sdlProj, ".winc", "run.json")));
    assert(sdlRun["debug"].array[0]["program"].str == "out/sdl_demo_bin" ~ EXE_SUFFIX);
    assert(sdlRun["debug"].array[0]["build"].str == "dub build --compiler=ldc2 --config=default --build=release --skip-registry=all");
    assert(buildDubCommandLine("build", "dmd", "", true, "my build") == `dub build --compiler=dmd --build="my build" --skip-registry=all`);

    // Verify embedded Windows LSP proxy source compiles cleanly.
    verifyWindowsProxyCompiles();

    import std.stdio : writeln;
    writeln("self-test OK");
    return 0;
}

private void verifyWindowsProxyCompiles()
{
    version (Windows)
    {
        auto compiler = findDCompiler();
        if (!compiler.length)
            return;
        auto tmp = makeTempDir("winc-dcd-proxy-check-");
        scope (exit)
            rmdirQuiet(tmp);
        auto src = buildPath(tmp, "dcd_lsp_proxy.d");
        write(src, WINDOWS_LSP_PROXY_D);
        auto res = execute([compiler, "-o-", src], null, Config.none, size_t.max, tmp);
        if (res.status != 0)
            throw new Exception("Embedded WINDOWS_LSP_PROXY_D failed to compile:\n" ~ res.output.strip());
    }
}

int main(string[] args)
{
    import std.stdio : writeln;
    auto log = function(string msg) { writeln(msg); stdout.flush(); };

    bool force = false;
    bool gitExclude = true;
    bool skipRegistry = false;
    string compiler = "dmd";
    string dubConfig = environment.get("DLANG_DUB_CONFIG", "").strip();
    string dubBuildType = environment.get("DLANG_DUB_BUILD", "").strip();
    string dubSubcmd = "";
    string mode;
    string target;
    bool needTarget = false;
    bool needDubSubcmd = false;

    for (size_t i = 1; i < args.length; ++i)
    {
        auto a = args[i];
        if (a == "--force")
            force = true;
        else if (a == "--no-git-exclude")
            gitExclude = false;
        else if (a == "--skip-registry" || a == "--skip-registry=all")
            skipRegistry = true;
        else if (a == "--compiler" && i + 1 < args.length)
            compiler = args[++i];
        else if (a == "--config" && i + 1 < args.length && !args[i + 1].startsWith("--"))
            dubConfig = args[++i];
        else if (a.startsWith("--config="))
            dubConfig = a["--config=".length .. $].strip();
        else if (a == "--build" && i + 1 < args.length && !args[i + 1].startsWith("--"))
            dubBuildType = args[++i];
        else if (a.startsWith("--build="))
            dubBuildType = a["--build=".length .. $].strip();
        else if (a == "--self-test")
            mode = "self-test";
        else if (a == "--install-dcd" || a == "--install")
            mode = "install-dcd";
        else if (a == "--install-serve-d")
            mode = "install-serve-d";
        else if (a == "--install-tools")
            mode = "install-tools";
        else if (a == "--reinstall-proxy")
            mode = "reinstall-proxy";
        else if (a == "--run")
        {
            mode = "run";
            needTarget = true;
        }
        else if (a == "--dub")
        {
            mode = "dub";
            needDubSubcmd = true;
            needTarget = true;
        }
        else if (a == "--setup")
        {
            mode = "setup";
            needTarget = true;
        }
        else if (a == "--dub-init")
        {
            mode = "dub-init";
            needTarget = true;
        }
        else if (a == "--print-import-paths")
        {
            mode = "print-import-paths";
            needTarget = true;
        }
        else if (needDubSubcmd && !a.startsWith("--"))
        {
            dubSubcmd = a;
            needDubSubcmd = false;
        }
        else if (needTarget && !target.length && !a.startsWith("--"))
        {
            target = a;
            needTarget = false;
        }
    }

    try
    {
        final switch (mode)
        {
        case "":
            return runDaemon();
        case "self-test":
            return runSelfTest();
        case "run":
            {
                auto wsRoot = environment.get("DLANG_PROJECT_ROOT", "").strip();
                if (!wsRoot.length)
                {
                    try
                        wsRoot = getcwd();
                    catch (Exception)
                        wsRoot = "";
                }
                return runSmart(target, compiler, dubConfig, skipRegistry, wsRoot, dubBuildType);
            }
        case "dub":
            if (dubSubcmd != "build" && dubSubcmd != "test" && dubSubcmd != "run" && dubSubcmd != "clean")
                throw new Exception("Unsupported --dub subcommand: " ~ dubSubcmd);
            return runDubCmd(dubSubcmd, target, compiler, dubConfig, skipRegistry, dubBuildType);
        case "install-dcd":
            {
                string serverPath;
                if (!installDcd(force, log, serverPath))
                    writeln("DCD already installed: " ~ serverPath);
                return 0;
            }
        case "install-serve-d":
            {
                string serverPath;
                if (!installServeD(force, log, serverPath))
                    writeln("serve-d already installed: " ~ serverPath);
                return 0;
            }
        case "install-tools":
            writeln(installTools(force, log, compiler));
            return 0;
        case "reinstall-proxy":
            {
                version (Windows)
                {
                    auto binDir = defaultBinDir();
                    auto realBin = buildPath(binDir, "dcd-server-bin.exe");
                    if (!exists(realBin) || !isFile(realBin))
                        throw new Exception("dcd-server-bin.exe not found in " ~ binDir ~ "; run --install-dcd first.");
                    auto proxy = compileWindowsProxy(binDir);
                    bool wroteStdlib = writeStdlibConf(binDir);
                    writeln("Recompiled proxy: ", proxy, wroteStdlib ? " (updated dcd-stdlib.txt)" : "");
                    return 0;
                }
                else
                {
                    writeln("Windows proxy is not needed on this platform.");
                    return 0;
                }
            }
        case "setup":
            {
                string summary;
                if (!setupProject(target, force, gitExclude, log, summary, compiler, dubConfig, skipRegistry, true, dubBuildType))
                    writeln(summary);
                return 0;
            }
        case "dub-init":
            dubInitProject(target, gitExclude, log, compiler, dubConfig, skipRegistry, dubBuildType);
            return 0;
        case "print-import-paths":
            {
                auto root = findDubProjectRoot(target);
                foreach (p; collectImportPaths(root, true, skipRegistry))
                    writeln(p);
                return 0;
            }
        }
    }
    catch (Exception e)
    {
        stderr.writeln("Error: ", e.msg);
        return 1;
    }
}
