/* The host panel. Briefcase only installs packages that ship a UE4SS C++ mod (dlls/main.dll), so this is
   it. It exports no start_mod, so UE4SS logs a warning, calls FreeLibrary on it and runs the Lua mod in
   Scripts/. DllMain pins the module so that FreeLibrary is a no-op, then serves the panel page and the
   HTTP API on 127.0.0.1:8790 from a background thread.

   It never calls into the game. Like the Python companion, it appends requests to Data/commands.jsonl
   and reads the Lua mod's replies from Data/results.jsonl. */
#define _CRT_SECURE_NO_WARNINGS
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>
#include <shellapi.h>
#include <objbase.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "ole32.lib")

#define PORT 8790
#define MAX_HEAD 8192
#define MAX_BODY (64 * 1024)
#define MAX_PROFILE (4 * 1024 * 1024)
#define ANSWER_TIMEOUT_MS 10000
#define MAX_CLIENTS 16

static HMODULE module;
static wchar_t data_dir[MAX_PATH], instance_dir[MAX_PATH];
static volatile LONG clients;
static volatile LONGLONG last_ping;

/* Browsers send GETs anywhere without asking, so only commands that change nothing answer to GET. */
static const char *read_only[] = {"status", "players", "effects", "weapons", "snapshot", "presets"};

static wchar_t *data_path(const wchar_t *name, wchar_t *path)
{
    swprintf_s(path, MAX_PATH, L"%s\\%s", data_dir, name);
    return path;
}

static FILE *open_data(const wchar_t *name, const wchar_t *mode)
{
    wchar_t path[MAX_PATH];
    return _wfopen(data_path(name, path), mode);
}

static void log_line(const char *text)
{
    FILE *f = open_data(L"panel.log", L"a");
    if (!f) return;
    SYSTEMTIME t;
    GetLocalTime(&t);
    fprintf(f, "%02d:%02d:%02d %s\n", t.wHour, t.wMinute, t.wSecond, text);
    fclose(f);
}

static long long results_size(void)
{
    FILE *f = open_data(L"results.jsonl", L"rb");
    if (!f) return 0;
    _fseeki64(f, 0, SEEK_END);
    long long size = _ftelli64(f);
    fclose(f);
    return size;
}

/* The complete reply line that contains needle, read from *offset on. Returns a malloc'd string or NULL. */
static char *find_reply(long long *offset, const char *needle)
{
    FILE *f = open_data(L"results.jsonl", L"rb");
    if (!f) return NULL;
    _fseeki64(f, 0, SEEK_END);
    long long size = _ftelli64(f);
    if (size < *offset) *offset = 0; /* the mod restarted and cleared the file */
    char *text = malloc((size_t)(size - *offset) + 1);
    _fseeki64(f, *offset, SEEK_SET);
    size_t length = fread(text, 1, (size_t)(size - *offset), f);
    fclose(f);
    text[length] = 0;

    char *found = strstr(text, needle);
    char *end = found ? strchr(found, '\n') : NULL;
    if (end) {
        char *start = found;
        while (start > text && start[-1] != '\n') start--;
        *end = 0;
        memmove(text, start, end - start + 1);
        return text;
    }
    char *last = strrchr(text, '\n');
    if (last && !found) *offset += last - text + 1;
    free(text);
    return NULL;
}

/* The arguments travel as a JSON string that the mod decodes on its own, so they can't change the request. */
static char *ask_mod(const char *cmd, const char *args)
{
    static volatile LONG counter;
    char rid[32], needle[40];
    sprintf_s(rid, sizeof rid, "panel-%lx-%lx", GetTickCount(), InterlockedIncrement(&counter));
    sprintf_s(needle, sizeof needle, "\"%s\"", rid);
    long long offset = results_size();

    size_t size = strlen(args) * 6 + 128;
    char *line = malloc(size);
    char *out = line + sprintf_s(line, size, "{\"rid\":\"%s\",\"cmd\":\"%s\",\"args_text\":\"", rid, cmd);
    for (const unsigned char *c = (const unsigned char *)args; *c; c++) {
        if (*c == '"' || *c == '\\') *out++ = '\\';
        if (*c < 0x20) out += sprintf_s(out, 7, "\\u%04x", *c);
        else *out++ = *c;
    }
    out += sprintf_s(out, 4, "\"}\n");

    /* With append-only access Windows writes each line at the end in one piece, whoever else appends. */
    wchar_t path[MAX_PATH];
    HANDLE file = CreateFileW(data_path(L"commands.jsonl", path), FILE_APPEND_DATA,
                              FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_ALWAYS, 0, NULL);
    DWORD written;
    BOOL sent = file != INVALID_HANDLE_VALUE && WriteFile(file, line, (DWORD)(out - line), &written, NULL);
    if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
    free(line);
    if (!sent) return NULL;

    for (int waited = 0; waited < ANSWER_TIMEOUT_MS; waited += 50) {
        Sleep(50);
        char *reply = find_reply(&offset, needle);
        if (reply) return reply;
    }
    return NULL;
}

static void send_all(SOCKET client, const char *data, size_t length)
{
    while (length > 0) {
        int sent = send(client, data, (int)min(length, 1 << 20), 0);
        if (sent <= 0) return;
        data += sent;
        length -= sent;
    }
}

static void respond(SOCKET client, const char *status, const char *type, const char *body, size_t length)
{
    char head[256];
    int n = sprintf_s(head, sizeof head,
        "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        status, type, length);
    send_all(client, head, n);
    send_all(client, body, length);
}

static void fail(SOCKET client, const char *status, const char *error)
{
    char body[256];
    int n = sprintf_s(body, sizeof body, "{\"ok\":false,\"error\":\"%s\"}", error);
    respond(client, status, "application/json", body, n);
}

/* The value of a request header, cut at its line end, or "" when it is missing. */
static const char *header(char *head, const char *name, char *value, size_t size)
{
    size_t length = strlen(name);
    value[0] = 0;
    for (char *line = strstr(head, "\r\n"); line; line = strstr(line + 2, "\r\n")) {
        if (_strnicmp(line + 2, name, length) || line[2 + length] != ':') continue;
        const char *start = line + 3 + length;
        while (*start == ' ') start++;
        size_t n = strcspn(start, "\r\n");
        if (n < size) {
            memcpy(value, start, n);
            value[n] = 0;
        }
        break;
    }
    return value;
}

static int is_command(const char *name)
{
    size_t n = strlen(name);
    return n > 0 && n <= 32 && strspn(name, "abcdefghijklmnopqrstuvwxyz_") == n;
}

static void serve_panel(SOCKET client)
{
    HRSRC resource = FindResourceA(module, "PANEL", RT_RCDATA);
    respond(client, "200 OK", "text/html; charset=utf-8", LockResource(LoadResource(module, resource)),
            SizeofResource(module, resource));
}

/* Profiles `apply` accepts: <instance>\HotProfiles\*.json. File names can't hold quotes, backslashes or
   control characters, so they need no JSON escaping. */
static void serve_profiles(SOCKET client)
{
    wchar_t pattern[MAX_PATH];
    _snwprintf_s(pattern, MAX_PATH, _TRUNCATE, L"%s\\HotProfiles\\*.json", instance_dir);
    char body[16384], name[MAX_PATH * 3];
    int n = sprintf_s(body, sizeof body, "{\"ok\":true,\"result\":["), first = 1;
    WIN32_FIND_DATAW found;
    HANDLE search = FindFirstFileW(pattern, &found);
    if (search != INVALID_HANDLE_VALUE) {
        do {
            *wcsrchr(found.cFileName, L'.') = 0;
            WideCharToMultiByte(CP_UTF8, 0, found.cFileName, -1, name, sizeof name, NULL, NULL);
            if (n + strlen(name) + 8 > sizeof body) break;
            n += sprintf_s(body + n, sizeof body - n, "%s\"%s\"", first ? "" : ",", name);
            first = 0;
        } while (FindNextFileW(search, &found));
        FindClose(search);
    }
    n += sprintf_s(body + n, sizeof body - n, "]}");
    respond(client, "200 OK", "application/json", body, n);
}

static int is_profile_name(const char *name)
{
    size_t n = strlen(name);
    return n > 0 && n <= 64 &&
           strspn(name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") == n;
}

/* <instance>\HotProfiles\<name>.json, or 0 when the name isn't allowed or the path is too long. */
static int profile_path(const char *name, wchar_t *path)
{
    return is_profile_name(name) &&
           _snwprintf_s(path, MAX_PATH, _TRUNCATE, L"%s\\HotProfiles\\%S.json", instance_dir, name) >= 0;
}

static void send_file(SOCKET client, const wchar_t *path)
{
    FILE *f = _wfopen(path, L"rb");
    if (!f) { fail(client, "404 Not Found", "no such profile"); return; }
    _fseeki64(f, 0, SEEK_END);
    long long size = _ftelli64(f);
    _fseeki64(f, 0, SEEK_SET);
    char *text = size >= 0 && size <= MAX_PROFILE ? malloc((size_t)size + 1) : NULL;
    size_t length = text ? fread(text, 1, (size_t)size, f) : 0;
    fclose(f);
    if (!text) { fail(client, "413 Payload Too Large", "the profile is larger than 4 MB"); return; }
    respond(client, "200 OK", "application/json", text, length);
    free(text);
}

/* /profiles/<name> reads or replaces a HotProfiles file, /profiles/<name>/delete and /rename/<new> manage it.
   @current is the profile the server runs, without timed changes; @defaults is the game's template. */
static void serve_profile_file(SOCKET client, int post, char *route, const char *body)
{
    wchar_t path[MAX_PATH], other[MAX_PATH];
    char *action = strchr(route, '/');
    if (action) *action++ = 0;
    if (!post && !strcmp(route, "@current")) {
        _snwprintf_s(path, MAX_PATH, _TRUNCATE, L"%s\\base-profile.json", data_dir);
        if (GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES)
            _snwprintf_s(path, MAX_PATH, _TRUNCATE, L"%s\\CommunityBalanceProfile.json", instance_dir);
        if (GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES) /* a manual install, like main.lua's fallback */
            wcscpy_s(path, MAX_PATH, L"..\\..\\CommunityBalanceProfile.json");
        send_file(client, path);
        return;
    }
    if (!post && !strcmp(route, "@defaults")) {
        send_file(client, L"..\\..\\Community Balance Template\\CommunityBalanceProfile.default.json");
        return;
    }
    if (!profile_path(route, path)) { fail(client, "400 Bad Request", "profile names use letters, digits, - and _"); return; }
    if (!post) { send_file(client, path); return; }

    BOOL done;
    if (!action) {
        if (*body != '{') { fail(client, "400 Bad Request", "send the profile as a JSON object"); return; }
        if (_snwprintf_s(other, MAX_PATH, _TRUNCATE, L"%s.%lu.tmp", path, GetCurrentThreadId()) < 0)
            { fail(client, "400 Bad Request", "the server's folder path is too long for this name"); return; }
        wchar_t folder[MAX_PATH];
        _snwprintf_s(folder, MAX_PATH, _TRUNCATE, L"%s\\HotProfiles", instance_dir);
        CreateDirectoryW(folder, NULL);
        FILE *f = _wfopen(other, L"wb");
        size_t length = strlen(body);
        done = f && fwrite(body, 1, length, f) == length;
        done = f && !fclose(f) && done && MoveFileExW(other, path, MOVEFILE_REPLACE_EXISTING);
    } else if (!strcmp(action, "delete")) {
        done = DeleteFileW(path);
    } else if (!strncmp(action, "rename/", 7) && profile_path(action + 7, other)) {
        done = MoveFileExW(path, other, 0);
    } else {
        fail(client, "404 Not Found", "use /profiles/<name>, /profiles/<name>/delete or /profiles/<name>/rename/<new>");
        return;
    }
    if (!done) { fail(client, "409 Conflict", "couldn't change the profile; does it exist, or does the new name already?"); return; }
    respond(client, "200 OK", "application/json", "{\"ok\":true,\"result\":null}", 25);
}

static void serve_command(SOCKET client, int post, const char *command, char *body)
{
    if (!is_command(command)) { fail(client, "404 Not Found", "no such command"); return; }
    if (!strcmp(command, "profiles")) { serve_profiles(client); return; }
    if (!post) {
        int allowed = 0;
        for (int i = 0; i < _countof(read_only); i++) allowed |= !strcmp(command, read_only[i]);
        if (!allowed) { fail(client, "405 Method Not Allowed", "this command changes the match; use POST"); return; }
    }
    char *reply = ask_mod(command, *body ? body : "{}");
    if (!reply) { fail(client, "504 Gateway Timeout", "the mod did not answer; is the server running?"); return; }
    const char *ok = strstr(reply, "\"ok\"");
    ok = ok ? ok + 4 + strspn(ok + 4, " :") : "";
    respond(client, strncmp(ok, "true", 4) ? "400 Bad Request" : "200 OK", "application/json", reply, strlen(reply));
    free(reply);
}

static void serve_request(SOCKET client, char *request)
{
    int received = 0, n;
    char *body = NULL;
    while (!body && received < MAX_HEAD && (n = recv(client, request + received, MAX_HEAD - received, 0)) > 0) {
        received += n;
        request[received] = 0;
        body = strstr(request, "\r\n\r\n");
    }
    if (!body) return;
    *body = 0;
    body += 4;

    char method[8] = "", path[200] = "", value[64];
    sscanf_s(request, "%7s %199s", method, (unsigned)sizeof method, path, (unsigned)sizeof path);
    int post = !strcmp(method, "POST");
    if (!post && strcmp(method, "GET")) { fail(client, "405 Method Not Allowed", "use GET or POST"); return; }

    /* A web page can point its own name at 127.0.0.1 (DNS rebinding); its requests then carry its name. */
    header(request, "Host", value, sizeof value);
    if (strcmp(value, "127.0.0.1:8790") && strcmp(value, "localhost:8790"))
        { fail(client, "403 Forbidden", "open the panel at http://127.0.0.1:8790"); return; }

    if (!strcmp(path, "/")) { serve_panel(client); return; }
    if (!strcmp(path, "/ping")) {
        last_ping = GetTickCount64();
        respond(client, "200 OK", "application/json", "{\"ok\":true}", 11);
        return;
    }
    int profile = !strncmp(path, "/profiles/", 10);
    if (!profile && strncmp(path, "/v1/", 4)) { fail(client, "404 Not Found", "use /v1/<command>"); return; }

    size_t length = 0;
    if (post) {
        /* Browsers send plain-text POSTs anywhere without asking; JSON needs their permission first. */
        if (_strnicmp(header(request, "Content-Type", value, sizeof value), "application/json", 16))
            { fail(client, "415 Unsupported Media Type", "send the arguments as application/json"); return; }
        length = strtoul(header(request, "Content-Length", value, sizeof value), NULL, 10);
        if (length > (profile ? MAX_PROFILE : MAX_BODY)) { fail(client, "413 Payload Too Large", "the body is too large"); return; }
    }
    char *content = malloc(length + 1);
    if (!content) { fail(client, "503 Service Unavailable", "out of memory"); return; }
    size_t have = min((size_t)(request + received - body), length);
    memcpy(content, body, have);
    while (have < length && (n = recv(client, content + have, (int)(length - have), 0)) > 0) have += n;
    content[have] = 0;
    if (have == length) {
        if (profile) serve_profile_file(client, post, path + 10, content);
        else serve_command(client, post, path + 4, content);
    }
    free(content);
}

static DWORD WINAPI serve_client(LPVOID socket)
{
    SOCKET client = (SOCKET)socket;
    DWORD timeout = 5000;
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, (const char *)&timeout, sizeof timeout);
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, (const char *)&timeout, sizeof timeout);
    char *request = malloc(MAX_HEAD + 1);
    serve_request(client, request);
    free(request);
    shutdown(client, SD_SEND);
    closesocket(client);
    InterlockedDecrement(&clients);
    return 0;
}

/* Data/config.json is the one file Briefcase keeps when it updates the mod; "openPanel": false turns this off. */
static int wants_panel(void)
{
    char text[4096] = "";
    FILE *f = open_data(L"config.json", L"rb");
    if (f) {
        text[fread(text, 1, sizeof text - 1, f)] = 0;
        fclose(f);
    }
    const char *key = strstr(text, "\"openPanel\"");
    return !key || strncmp(key + 11 + strspn(key + 11, " \t\r\n:"), "false", 5);
}

/* Opens the panel in the default browser when the server starts, unless a panel page already reconnected:
   an open page pings every 5 s, even in a background tab. */
static DWORD WINAPI open_panel(LPVOID unused)
{
    Sleep(12000);
    if (GetTickCount64() - last_ping < 12000 || !wants_panel()) return 0;
    CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    ShellExecuteW(NULL, L"open", L"http://127.0.0.1:8790/", NULL, NULL, SW_SHOWNORMAL);
    return 0;
}

static SOCKET listen_on_port(void)
{
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    BOOL exclusive = TRUE;
    setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char *)&exclusive, sizeof exclusive);
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (struct sockaddr *)&addr, sizeof addr) == 0 && listen(s, SOMAXCONN) == 0) return s;
    char msg[96];
    sprintf_s(msg, sizeof msg, "panel: cannot listen on 127.0.0.1:%d (error %d), retrying", PORT, WSAGetLastError());
    log_line(msg);
    closesocket(s);
    return INVALID_SOCKET;
}

static DWORD WINAPI serve(LPVOID unused)
{
    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);
    SOCKET server;
    while ((server = listen_on_port()) == INVALID_SOCKET) Sleep(5000);
    log_line("panel: listening on http://127.0.0.1:8790");
    CloseHandle(CreateThread(NULL, 0, open_panel, NULL, 0, NULL));
    for (;;) {
        SOCKET client = accept(server, NULL, NULL);
        if (client == INVALID_SOCKET) continue;
        /* Each client is a thread in the game process; slow ones can't pile up past this. */
        HANDLE thread = InterlockedIncrement(&clients) <= MAX_CLIENTS
                            ? CreateThread(NULL, 0, serve_client, (LPVOID)client, 0, NULL) : NULL;
        if (thread) {
            CloseHandle(thread);
        } else {
            closesocket(client);
            InterlockedDecrement(&clients);
        }
    }
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    if (reason != DLL_PROCESS_ATTACH) return TRUE;
    HMODULE pinned;
    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN, (LPCWSTR)DllMain, &pinned);
    module = instance;

    GetModuleFileNameW(instance, data_dir, MAX_PATH); /* <mod>\dlls\main.dll -> <mod>\Data */
    for (int i = 0; i < 2; i++) *wcsrchr(data_dir, L'\\') = 0;
    wcscpy_s(instance_dir, MAX_PATH, data_dir); /* <instance>\ue4ss\Mods\dihotbalance -> <instance> */
    for (int i = 0; i < 3; i++) *wcsrchr(instance_dir, L'\\') = 0;
    wcscat_s(data_dir, MAX_PATH, L"\\Data");

    CloseHandle(CreateThread(NULL, 0, serve, NULL, 0, NULL));
    return TRUE;
}
