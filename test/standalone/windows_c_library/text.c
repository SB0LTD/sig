// Printing, files, directories, options and the floating-point environment.
// What it prints has to be text.txt.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <wctype.h>
#include <stdarg.h>
#include <fenv.h>
#include <dirent.h>
#include <ftw.h>
#include <getopt.h>
#include <search.h>
#include <libgen.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <unistd.h>
#include <malloc.h>
#include <errno.h>
#include <math.h>
#include <io.h>
#include <direct.h>
#include <fcntl.h>
static int seen;
static int cb(const char*p,const struct stat*st,int f,struct FTW*w){printf("ftw %s %d %d %d\n",p,f,w->level,w->base);seen++;return 0;}
static int cmp(const void*a,const void*b){return strcmp(a,b);}
static void wk(const void*n,VISIT v,int l){if(v==postorder||v==leaf)printf("%s ",*(char**)n);}
int __cdecl main(int argc,char**argv){_setmode(1,_O_BINARY);
 char b[200];wchar_t w[200];int n;
 n=__mingw_snprintf(b,200,"%I64d %Lf %d|%5s|%-5d|%+.3e|%g|%a|%llx|%zu|%hhd|%%|%c|%ls",-5000000000LL,1.25L,7,"ab",42,12345.678,1e-5,1.0,0xfedcba9876543210ULL,(size_t)9,(char)-3,'x',L"wide");printf("%d [%s]\n",n,b);
 n=__mingw_snprintf(b,200,"%.20Lg %.0f %.0f %#x %08.3f %Lg %f",0.5L,0.5,1.5,255,-3.14159,1e300L,INFINITY);printf("%d [%s]\n",n,b);
 n=__mingw_snwprintf(w,200,L"%d %s %ls %.3Lf",3,"na",L"wi",2.5L);printf("%d [%ls]\n",n,w);
 n=snprintf(b,3,"abcd");printf("%d [%s]\n",n,b);
 memset(b,'z',5);n=_snprintf(b,3,"abc");printf("%d %c\n",n,b[3]);n=_snprintf(b,3,"abcd");printf("%d\n",n);
 char*p;n=asprintf(&p,"%d-%s",12,"as");printf("%d %s\n",n,p);free(p);
 __mingw_printf("%Lf %s\n",3.5L,"direct");fprintf(stdout,"%s %.2f\n","plain",2.345);wprintf(L"w%d\n",5);
 int modes[]={FE_TONEAREST,FE_DOWNWARD,FE_UPWARD,FE_TOWARDZERO};volatile double one=1,three=3,z=0;
 for(int i=0;i<4;i++){n=fesetround(modes[i]);volatile double r=one/three,q=-one/three;printf("%d %d %a %a\n",n,fegetround()==modes[i],r,q);}fesetround(FE_TONEAREST);
 feclearexcept(FE_ALL_EXCEPT);volatile double r=one/z;printf("dz %d in %d\n",!!fetestexcept(FE_DIVBYZERO),!!fetestexcept(FE_INVALID));fesetround(FE_UPWARD);printf("kept %d\n",!!fetestexcept(FE_DIVBYZERO));fesetround(FE_TONEAREST);
 fenv_t e;feholdexcept(&e);printf("held %d\n",fetestexcept(FE_ALL_EXCEPT));feraiseexcept(FE_OVERFLOW);feupdateenv(&e);printf("upd %d %d\n",!!fetestexcept(FE_DIVBYZERO),!!fetestexcept(FE_OVERFLOW));fesetenv(FE_DFL_ENV);printf("dfl %d %Lg\n",fetestexcept(FE_ALL_EXCEPT),1.0L/3);
 char t[]="mwtXXXXXX";printf("mkd %d\n",mkdtemp(t)!=0);chdir(t);_mkdir("a");_mkdir("a/b");_mkdir("a/b/c");fclose(fopen("a/f","w"));fclose(fopen("a/b/g","w"));
 DIR*d=opendir("a");struct dirent*de;int c=0;while((de=readdir(d)))c++;printf("dir %d\n",c);rewinddir(d);de=readdir(d);printf("%s %ld\n",de->d_name,telldir(d));closedir(d);printf("none %d %d\n",opendir("nix")==0,errno==ENOENT);
 _WDIR*wd=_wopendir(L"a/b");struct _wdirent*we;c=0;while((we=_wreaddir(wd)))c+=wcslen(we->d_name);printf("wdir %d\n",c);_wclosedir(wd);
 printf("rc %d\n",nftw("a",cb,1,0));printf("rc %d\n",nftw("a",cb,5,FTW_DEPTH));printf("seen %d\n",seen);
 char s[]="sXXXXXX";int fd=mkstemp(s);printf("mks %d\n",fd>=0);close(fd);unlink(s);printf("acc %d %d\n",access("a/f",R_OK),access("zz",F_OK));
 unlink("a/f");unlink("a/b/g");rmdir("a/b/c");rmdir("a/b");rmdir("a");chdir("..");printf("rm %d\n",rmdir(t));
 char*av[]={"p","x","-a","-bval","y","--long=3","--flag","z",0};int fl=0;struct option lo[]={{"long",1,0,'l'},{"flag",0,&fl,9},{0}};int ch;
 while((ch=getopt_long(8,av,"ab:",lo,0))!=-1)printf("opt %d %s\n",ch,optarg?optarg:"-");printf("ind %d fl %d %s %s %s\n",optind,fl,av[5],av[6],av[7]);
 optind=1;char*a2[]={"p","-q",0};opterr=0;printf("%c %c\n",getopt(2,a2,"a"),optopt);
 void*root=0;char*k[]={"m","c","x","a","d"};for(int i=0;i<5;i++)tsearch(k[i],&root,cmp);tdelete("c",&root,cmp);twalk(root,wk);printf("%d %d\n",tfind("x",&root,cmp)!=0,tfind("c",&root,cmp)==0);
 char d1[]="/a/b/c.x",d2[]="/a/b/c.x";printf("%s %s\n",dirname(d1),basename(d2));
 struct timeval tv;printf("tod %d\n",gettimeofday(&tv,0)==0&&labs(tv.tv_sec-time(0))<2);
 void*m=__mingw_aligned_malloc(100,64);printf("al %d\n",((size_t)m&63)==0);m=__mingw_aligned_realloc(m,1000,64);printf("al %d\n",((size_t)m&63)==0);__mingw_aligned_free(m);
 printf("%d %d %d %d\n",btowc('A'),wctob(L'B'),mbsinit(0)!=0,!!iswctype(L'a',wctype("alpha")));wchar_t ws[]=L"q,r",*sv,*tk=wcstok(ws,L",",&sv);printf("%ls %ls\n",tk,sv);
 usleep(1000);sleep(0);printf("end\n");return 0;}
