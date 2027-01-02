// Arguments, constructors, what runs at the end, threads, and the handler of signals.
#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
#include <setjmp.h>
#include <assert.h>
#include <locale.h>
#include <string.h>
#include <windows.h>
#include <io.h>
#include <fcntl.h>
extern int _dowildcard;extern int __argc;extern char**__argv;
static void a1(void){puts("a1");}static void a2(void){puts("a2");}static void q(void){puts("quick");}
static jmp_buf j;static void h(int s){signal(SIGSEGV,h);printf("sig %d\n",s);fflush(stdout);_exit(7);}
static __thread int t=5;static DWORD WINAPI th(void*p){t++;*(int*)p=t;return 0;}
__attribute__((constructor))static void c(void){_setmode(1,_O_BINARY);puts("ctor");}__attribute__((destructor))static void d(void){puts("dtor");}
int __cdecl main(int argc,char**argv,char**env){int r=0;printf("%d %d %s %s\n",argc,argc==__argc,argv[1],argv[argc-1]);int n=0;while(env&&env[n])n++;printf("%d\n",n>3);
 atexit(a1);_onexit((_onexit_t)a2);at_quick_exit(q);printf("%f\n",1.5);HANDLE x=CreateThread(0,0,th,&r,0,0);WaitForSingleObject(x,-1);printf("%d %d\n",r,t);
 int v=setjmp(j);if(!v)longjmp(j,3);printf("jmp %d dig %d\n",v,localeconv()->int_frac_digits);
 if(!strcmp(argv[1],"segv")){signal(SIGSEGV,h);*(volatile int*)0=1;}
 if(!strcmp(argv[1],"quick"))quick_exit(4);
 return argc+40;}
