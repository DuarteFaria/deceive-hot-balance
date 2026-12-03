/* Briefcase only installs packages that ship a UE4SS C++ mod (dlls/main.dll). This one is empty:
   UE4SS logs that it exports no start_mod and keeps running the Lua mod in Scripts/. */
#include <windows.h>

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    return TRUE;
}
