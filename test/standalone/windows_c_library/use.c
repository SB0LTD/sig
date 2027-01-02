// See library.c.
#include <windows.h>
#include <stdio.h>
extern int shared;int*const ps=&shared;int twice(int);
int __cdecl main(void){printf("%d %d %d\n",shared,*ps,twice(4));shared=5;printf("%d\n",*ps);return 0;}
