// Reading numbers and text, also against those of Windows; identifiers, strsafe.h.
// What it prints has to be numbers.txt.
#define _GNU_SOURCE
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shlobj.h>
#include <strsafe.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <errno.h>
#include <math.h>
#include <sys/stat.h>
#include <unistd.h>
#include <io.h>
#include <fcntl.h>
double __cdecl __strtod(const char*,char**);float __cdecl __mingw_strtof(const char*,char**);long double __cdecl __mingw_strtold(const char*,char**);long double __cdecl __mingw_wcstold(const wchar_t*,wchar_t**);double __cdecl __mingw_wcstod(const wchar_t*,wchar_t**);
double __cdecl __mingw_strtod(const char*,char**);
static void sd(const char*s){char*e;errno=0;double d=__mingw_strtod(s,&e);int a=errno;errno=0;float f=__mingw_strtof(s,&e);int b=errno;errno=0;long double l=__mingw_strtold(s,&e);int c=errno;unsigned long long q;memcpy(&q,&d,8);unsigned g;memcpy(&g,&f,4);
 printf("%.30s %016llx %d %08x %d rest %d\n",s,q,a,g,b,(int)strlen(e));
 // `long double` has more digits on x86.
 if(!(l!=l&&d!=d)&&sizeof l==8&&(l!=(long double)d||c!=a))printf("BAD long double\n");}
int __cdecl main(void){_setmode(1,_O_BINARY);
 const char*t[]={"1","0.1","-3.5e10","1e308","1.7976931348623157e308","1.7976931348623159e308","2e308","4.9e-324","2.4703282292062327e-324","2.4703282292062328e-324","2.2250738585072011e-308","1e-400","1e4932","1.18973149535723176502e4932","2e4932","3.6e-4951","1e-5000","123456789012345678901234567890","9007199254740993","9007199254740993.0000000000000000000000000000001","0x1.8p3","0x1.fffffffffffff8p0","0x1.fffffep127","0x1p-1074","0x1p-1075","inf","-infinity","nan","  +12abc","1e","1e+","0x",".5","5.",".","","3.4028235677973366e38","1.17549435e-38","7.0064923216240853546186479164495e-46","7.0064923216240853546186479164496e-46","0.000000000000000000000000000000000000000000000000000000000000000000000000000000000000001234567"};
 for(int i=0;i<sizeof t/sizeof*t;i++)sd(t[i]);
 srand(5);for(int i=0;i<3000;i++){char b[80];int n=0,k=1+rand()%35;if(rand()&1)b[n++]='-';int p=rand()%k;for(int j=0;j<k;j++){if(j==p)b[n++]='.';b[n++]='0'+rand()%10;}sprintf(b+n,"e%d",rand()%660-330);char*e;double a=__mingw_strtod(b,&e),c=strtod(b,&e);if(memcmp(&a,&c,8))printf("BAD %s %a %a\n",b,a,c);float x=__mingw_strtof(b,&e),y=strtof(b,&e);if(memcmp(&x,&y,4))printf("BADF %s %a %a\n",b,x,y);if(i%50==0)sd(b);}
 int a=0,b=0,n;long long q=0;double d=0;long double l=0;float f=0;char s[50]="",s2[50]="";wchar_t w[50]=L"";short h=0;unsigned u=0;char c=0;
 n=__mingw_sscanf("12 -5000000000 1.5 2.25 abc xyz","%d %I64d %lf %Lf %s %ls",&a,&q,&d,&l,s,w);printf("%d %d %lld %g %g %s %ls\n",n,a,q,d,(double)l,s,w);
 n=__mingw_sscanf("0x1f 017 77 ab9]z","%i %i %o %[a-c9]%c",&a,&b,&u,s,&c);printf("%d %d %d %u %s %c\n",n,a,b,u,s,c);
 char*m=0;n=__mingw_sscanf("hello world","%ms %n%5c",&m,&a,s2);printf("%d %s %d %.5s\n",n,m,a,s2);free(m);
 n=__mingw_sscanf("12","%d %d",&a,&b);printf("%d\n",n);n=__mingw_sscanf("","%d",&a);printf("%d\n",n);n=__mingw_sscanf("x","%d",&a);printf("%d\n",n);n=__mingw_sscanf("12:34","%*d:%hd",&h);printf("%d %d\n",n,h);
 n=__mingw_swscanf(L"7 foo 2.5",L"%d %s %f",&a,s,&f);printf("%d %d %s %g\n",n,a,s,f);
 n=sscanf("8 9.5 q","%d %lf %c",&a,&d,&c);printf("%d %d %g %c\n",n,a,d,c);n=swscanf(L"8 zz",L"%d %ls",&a,w);printf("%d %d %ls\n",n,a,w);
 FILE*o=fopen("t2.tmp","wb");fputs("10 20 1e5x rest",o);fclose(o);o=fopen("t2.tmp","rb");n=__mingw_fscanf(o,"%d %d %lf",&a,&b,&d);printf("%d %d %d %g %c\n",n,a,b,d,fgetc(o));n=fscanf(o,"%s",s);printf("%d %s\n",n,s);fclose(o);
 printf("tr %d",truncate("t2.tmp",4));struct stat st;printf(" %d %ld\n",stat("t2.tmp",&st),(long)st.st_size);struct _stat64 s6;printf("%d %d %d\n",_stat64(".",&s6),!!S_ISDIR(s6.st_mode),stat("./",&st));int fd=open("t2.tmp",O_RDWR);printf("%d",ftruncate64(fd,9));fstat(fd,&st);printf(" %ld %d\n",(long)st.st_size,S_ISREG(st.st_mode)!=0);close(fd);unlink("t2.tmp");printf("%d\n",stat("t2.tmp",&st));
 printf("%s %lld\n",lltoa(-1234567890123LL,s,10),wtoll(L"-99887766554"));
 wchar_t*we;printf("%a %a\n",__mingw_wcstod(L"0.1z",&we),(double)__mingw_wcstold(L"1e-3",&we));
 OLECHAR g[50];StringFromGUID2(&IID_IUnknown,g,50);printf("%ls\n",g);StringFromGUID2(&CLSID_ShellLink,g,50);printf("%ls\n",g);StringFromGUID2(&FOLDERID_Desktop,g,50);printf("%ls\n",g);
 char z[8];printf("%08lx %s\n",StringCchPrintfA(z,8,"%d-%s",42,"abcdefgh"),z);wchar_t y[20];printf("%08lx %ls\n",StringCchPrintfW(y,20,L"%d-%s",42,L"ab"),y);size_t len;StringCbLengthA(z,8,&len);printf("%d\n",(int)len);
 printf("%d\n",IN6_IS_ADDR_LOOPBACK(&in6addr_loopback)!=0);
 return 0;}
