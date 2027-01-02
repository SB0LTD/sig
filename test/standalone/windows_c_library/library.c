// A DLL whose data `use.c` takes without `dllimport`.
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <io.h>
#include <fcntl.h>
__declspec(dllexport) int shared=77;static void e(void){puts("dll atexit");fflush(stdout);}
__declspec(dllexport) int twice(int x){return 2*x;}
__attribute__((constructor))static void c(void){_setmode(1,_O_BINARY);puts("dll ctor");atexit(e);}
BOOL WINAPI DllMain(HINSTANCE h,DWORD r,void*p){printf("DllMain %d %d\n",(int)r,p!=0);fflush(stdout);return !getenv("DLLFAIL");}
