// pthread.h, semaphore.h and the threads of C++. `bad` counts what is wrong.
#include <pthread.h>
#include <semaphore.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <time.h>
#include <windows.h>
#include <thread>
#include <mutex>
#include <condition_variable>
#include <future>
#include <vector>
#include <atomic>
#include <chrono>
#define CK(x) do{if(!(x)){printf("FAIL %d %s\n",__LINE__,#x);bad++;}}while(0)
static int bad;static std::atomic<int> cnt,dt;
struct D{~D(){dt++;}};
static void*r1(void*p){cnt++;return (char*)p+1;}
static void deep(int n){D d;if(n==0)pthread_exit((void*)55);deep(n-1);}
static void*r2(void*){deep(5);return 0;}
static pthread_key_t key;static void kd(void*p){cnt+=(int)(intptr_t)p;}
static void*r3(void*){pthread_setspecific(key,(void*)100);return 0;}
static DWORD WINAPI w3(void*){pthread_setspecific(key,(void*)1000);return 0;}
static pthread_mutex_t m=PTHREAD_MUTEX_INITIALIZER,rm=PTHREAD_RECURSIVE_MUTEX_INITIALIZER,em=PTHREAD_ERRORCHECK_MUTEX_INITIALIZER;static pthread_cond_t cv=PTHREAD_COND_INITIALIZER;static pthread_rwlock_t rw=PTHREAD_RWLOCK_INITIALIZER;static sem_t sem;
static int shared,ready,cleaned;
static void*adder(void*){for(int i=0;i<20000;i++){pthread_mutex_lock(&m);shared++;pthread_mutex_unlock(&m);}return 0;}
static int q[16],qh,qt,sum;static pthread_cond_t ne=PTHREAD_COND_INITIALIZER,nf=PTHREAD_COND_INITIALIZER;
static void*prod(void*){for(int i=1;i<=5000;i++){pthread_mutex_lock(&m);while(qt-qh==16)pthread_cond_wait(&nf,&m);q[qt++%16]=i;pthread_cond_signal(&ne);pthread_mutex_unlock(&m);}return 0;}
static void*cons(void*){for(int i=1;i<=5000;i++){pthread_mutex_lock(&m);while(qt==qh)pthread_cond_wait(&ne,&m);sum+=q[qh++%16];pthread_cond_signal(&nf);pthread_mutex_unlock(&m);}return 0;}
static void cl(void*){cleaned++;pthread_mutex_unlock(&m);}static void cl2(void*){cleaned+=10;}
static void*cw(void*){pthread_mutex_lock(&m);void*n0=0;pthread_cleanup_push(cl,n0);ready=1;for(;;)pthread_cond_wait(&cv,&m);pthread_cleanup_pop(0);return 0;}
static void*sw(void*){void*n0=0;pthread_cleanup_push(cl2,n0);ready=2;sem_wait(&sem);pthread_cleanup_pop(0);return 0;}
static void*ns(void*){timespec t={30,0};ready=3;nanosleep(&t,0);return 0;}
static void*busy(void*){int o;pthread_setcanceltype(PTHREAD_CANCEL_ASYNCHRONOUS,&o);ready=4;for(volatile int i=0;;)i=i+1;return 0;}
static void*tc(void*){int o;pthread_setcancelstate(PTHREAD_CANCEL_DISABLE,&o);ready=5;Sleep(50);pthread_testcancel();cnt=77;pthread_setcancelstate(PTHREAD_CANCEL_ENABLE,&o);pthread_testcancel();cnt=78;return 0;}
static void*rd(void*){for(int i=0;i<5000;i++){pthread_rwlock_rdlock(&rw);if(shared&1)bad++;pthread_rwlock_unlock(&rw);}return 0;}
static void*wr(void*){for(int i=0;i<5000;i++){pthread_rwlock_wrlock(&rw);shared++;shared++;pthread_rwlock_unlock(&rw);}return 0;}
static pthread_once_t on=PTHREAD_ONCE_INIT;static void once(){Sleep(5);cnt++;}static void*ro(void*){pthread_once(&on,once);return 0;}
static pthread_barrier_t ba;static void*bw(void*){for(int i=0;i<200;i++)if(pthread_barrier_wait(&ba)==PTHREAD_BARRIER_SERIAL_THREAD)cnt++;return 0;}
static void cancel(void*(*f)(void*)){ready=0;pthread_t t;void*r=0;CK(!pthread_create(&t,0,f,0));while(!*(volatile int*)&ready)Sleep(1);Sleep(20);CK(!pthread_cancel(t));CK(!pthread_join(t,&r));CK(r==PTHREAD_CANCELED);}
thread_local D tld;struct E{int v;};
int main(){pthread_t t[16];void*r;
 for(int k=0;k<300;k++){for(int i=0;i<16;i++)CK(!pthread_create(t+i,0,r1,(void*)(intptr_t)i));for(int i=0;i<16;i++){CK(!pthread_join(t[i],&r));CK(r==(void*)(intptr_t)(i+1));}}CK(cnt==4800);puts("create");fflush(stdout);
 for(int k=0;k<500;k++){CK(!pthread_create(t,0,r1,0));CK(!pthread_detach(t[0]));}for(int i=0;i<200&&cnt!=5300;i++)Sleep(5);CK(cnt==5300);puts("detach");fflush(stdout);
 CK(!pthread_create(t,0,r2,0));CK(!pthread_join(t[0],&r));CK(r==(void*)55);printf("exit %d\n",(int)dt);fflush(stdout);
 cnt=0;CK(!pthread_key_create(&key,kd));pthread_create(t,0,r3,0);pthread_join(t[0],0);HANDLE h=CreateThread(0,0,w3,0,0,0);WaitForSingleObject(h,INFINITE);CK(cnt==1100);pthread_key_delete(key);puts("keys");fflush(stdout);
 for(int i=0;i<8;i++)pthread_create(t+i,0,adder,0);for(int i=0;i<8;i++)pthread_join(t[i],0);CK(shared==160000);puts("mutex");fflush(stdout);
 pthread_create(t,0,prod,0);pthread_create(t+1,0,cons,0);pthread_join(t[0],0);pthread_join(t[1],0);CK(sum==5000*5001/2);puts("cond");fflush(stdout);
 CK(!pthread_mutex_lock(&rm));CK(!pthread_mutex_lock(&rm));CK(!pthread_mutex_unlock(&rm));CK(!pthread_mutex_unlock(&rm));CK(pthread_mutex_unlock(&em)==EPERM);pthread_mutex_lock(&em);CK(pthread_mutex_lock(&em)==EDEADLK);CK(pthread_mutex_trylock(&em)==EBUSY);pthread_mutex_unlock(&em);
 sem_init(&sem,0,0);cancel(cw);CK(cleaned==1);CK(!pthread_mutex_trylock(&m));pthread_mutex_unlock(&m);puts("c1");fflush(stdout);cancel(sw);CK(cleaned==11);puts("c2");fflush(stdout);cancel(ns);puts("c3");fflush(stdout);cancel(busy);puts("c4");fflush(stdout);cancel(tc);CK(cnt==77);puts("cancel");fflush(stdout);
 shared=0;for(int i=0;i<8;i++)pthread_create(t+i,0,i<6?rd:wr,0);for(int i=0;i<8;i++)pthread_join(t[i],0);CK(shared==20000);puts("rw");fflush(stdout);
 cnt=0;for(int i=0;i<8;i++)pthread_create(t+i,0,ro,0);for(int i=0;i<8;i++)pthread_join(t[i],0);CK(cnt==1);cnt=0;pthread_barrier_init(&ba,0,4);for(int i=0;i<4;i++)pthread_create(t+i,0,bw,0);for(int i=0;i<4;i++)pthread_join(t[i],0);CK(cnt==200);CK(!pthread_barrier_destroy(&ba));puts("once barrier");fflush(stdout);
 timespec a,b;clock_gettime(CLOCK_REALTIME,&a);CK(llabs((long long)a.tv_sec-time(0))<2);b=a;b.tv_nsec+=50000000;if(b.tv_nsec>=1000000000){b.tv_nsec-=1000000000;b.tv_sec++;}DWORD t0=GetTickCount();pthread_mutex_lock(&m);CK(pthread_cond_timedwait(&cv,&m,&b)==ETIMEDOUT);pthread_mutex_unlock(&m);DWORD el=GetTickCount()-t0;CK(el>=30&&el<400);CK(sem_trywait(&sem)==-1&&errno==EAGAIN);CK(sem_timedwait(&sem,&b)==-1&&errno==ETIMEDOUT);sem_post(&sem);int v;sem_getvalue(&sem,&v);CK(v==1);CK(!sem_wait(&sem));CK(!sem_destroy(&sem));
 clock_gettime(CLOCK_MONOTONIC,&a);timespec sl={0,20000000};nanosleep(&sl,0);clock_gettime(CLOCK_MONOTONIC,&b);CK((b.tv_sec-a.tv_sec)*1000+(b.tv_nsec-a.tv_nsec)/1000000>=15);clock_getres(CLOCK_MONOTONIC,&a);CK(a.tv_nsec>0);
 char nm[16];CK(!pthread_setname_np(pthread_self(),"hello"));CK(!pthread_getname_np(pthread_self(),nm,16)&&!strcmp(nm,"hello"));pthread_attr_t at;size_t ss;pthread_attr_init(&at);pthread_attr_setstacksize(&at,1<<20);pthread_attr_getstacksize(&at,&ss);CK(ss==1<<20);int ds;pthread_attr_setdetachstate(&at,PTHREAD_CREATE_DETACHED);pthread_attr_getdetachstate(&at,&ds);CK(ds==PTHREAD_CREATE_DETACHED);CK(pthread_num_processors_np()>0);sched_yield();puts("misc");fflush(stdout);
 dt=0;std::thread([]{(void)&tld;}).join();CK(dt==1);std::mutex mm;std::condition_variable c2;bool go=false;std::vector<std::thread> v2;int n=0;for(int i=0;i<8;i++)v2.emplace_back([&]{std::unique_lock<std::mutex> l(mm);c2.wait(l,[&]{return go;});n++;});{std::lock_guard<std::mutex> l(mm);go=true;}c2.notify_all();for(auto&x:v2)x.join();CK(n==8);auto f=std::async(std::launch::async,[]{throw E{4};return 1;});try{f.get();CK(0);}catch(E&e){CK(e.v==4);}
 std::this_thread::sleep_for(std::chrono::milliseconds(5));printf("bad %d\n",bad);return bad!=0;}
