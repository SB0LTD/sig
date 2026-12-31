/* What exceptions need while the program runs, for C++ that Sig compiles for Visual C++ on x86-64
 * and ARM64. The compiler reads this file in front of every source with exceptions; the linker
 * keeps one copy of each function. Programs do not include it.
 *
 * Exceptions are thrown as Visual C++ throws them, by _CxxThrowException with its descriptions of
 * types, so they pass to and from code of that compiler and its library. The functions of Sig have
 * tables of their own for them, in the format of the Itanium ABI, with landing pads in the function
 * instead of functions for every catch and cleanup; __sig_eh_personality reads those.
 *
 * What a function has to destroy when an exception only passes is run on top of the stack, with the
 * registers of the function: code further up may still want the object, which lies in the frame of
 * the function that threw it. When a function here has the handler, the stack is cut back to it; an
 * object that is not in memory of __sig_eh_allocate is copied there first.
 */
#if defined(__cplusplus) && defined(_MSC_VER) && defined(_WIN64) && !defined(__SIG_EH_INCLUDED)
#define __SIG_EH_INCLUDED

namespace __sig_eh {

typedef unsigned long long word;
typedef unsigned int u32;

/* EXCEPTION_RECORD */
struct record { u32 code, flags; record *next; void *address; u32 count; word info[15]; };
/* DISPATCHER_CONTEXT, as far as it is the same on both processors. */
struct dispatch { word pc, image; const u32 *function; word frame, target; const char *context; void *personality; const unsigned char *table; void *history; };

/* The descriptions of a thrown type; numbers of 32 bits are places in the image. */
struct type { const void *functions; void *text; char name[1]; };
struct catchable { u32 flags, type; int at, vbptr, entry; u32 size, copy; };
struct catchables { u32 count, items[1]; };
struct thrown { u32 flags, destroy, forward, list; };

/* What a handler wants; the compiler writes it (zpm, src/cxx/ms_eh.sig). */
struct wanted { u32 flags, spare; const type *of; };
enum { is_const = 1, is_volatile = 2, is_unaligned = 4, is_reference = 8, is_pointer = 256 };
enum { by_reference_only = 2, has_virtual_base = 4 };

/* An exception that a function here handles; the object follows. The first two words are the same
 * in `run`, because landing pads read them. */
struct alignas(16) flight {
  int selector, handlers;
  word stack;
  /* What the handler gets, and how it is found in the object. */
  void *part;
  const catchable *how;
  word image;
  const thrown *info;
  /* What was being handled around it. */
  void *before[2];
  int flying, pointer, copied, spare;
  record r;
  word unused;
  /* Behind all others, right in front of the object. */
  word mark[2];
};
static_assert(sizeof(record) == 152 && sizeof(flight) == 256, "the compiler knows the size");

struct run { int selector, handlers; word stack; };

const u32 cxx_code = 0xe06d7363;
const word cookie = 0x5347695345482d31ull;

extern "C" {
void *__sig_eh_heap() noexcept __asm__("GetProcessHeap");
void *__sig_eh_take(void *heap, unsigned long flags, word size) noexcept __asm__("HeapAlloc");
int __sig_eh_give(void *heap, unsigned long flags, void *memory) noexcept __asm__("HeapFree");
void __sig_eh_unwind(word frame, word to, record *r, void *value, void *context, void *history) noexcept __asm__("RtlUnwindEx");
void **__sig_eh_current() noexcept __asm__("__current_exception");
void **__sig_eh_context() noexcept __asm__("__current_exception_context");
int *__sig_eh_passing() noexcept __asm__("__processing_throw");
[[noreturn]] void __sig_eh_stop() noexcept __asm__("__std_terminate");
[[noreturn]] void __sig_eh_raise(void *object, const void *info) __asm__("_CxxThrowException");
/* Runs a landing pad on top of the stack, with the registers in `context`, until it calls
 * __sig_eh_resume. */
void __sig_eh_run(run *x, const char *context, word code, word room) noexcept;
}

/* std::current_exception wants to see one. */
inline const word no_context[160] = {};

inline flight *owner(word object) noexcept {
  const word *mark = (const word *)object - 2;
  if (!object || (object & 15) || mark[0] != cookie || mark[1] != object - sizeof(flight)) return nullptr;
  return (flight *)(object - sizeof(flight));
}
inline flight *of_record(void *r) noexcept {
  return (flight *)((char *)r - __builtin_offsetof(flight, r));
}

inline bool same(const char *a, const char *b) noexcept {
  for (; *a == *b; ++a, ++b) if (!*a) return true;
  return false;
}

inline void *part_of(void *object, const catchable *how) noexcept {
  char *p = (char *)object + how->at;
  if (how->vbptr >= 0) p += how->vbptr + *(const int *)(*(const char **)((char *)object + how->vbptr) + how->entry);
  return p;
}

/* Which way of catching a thrown object fits; null: none. */
inline const catchable *fits(word image, const thrown *info, const wanted *w) noexcept {
  if (info->flags & ~w->flags & (is_const | is_volatile | is_unaligned)) return nullptr;
  const catchables *all = (const catchables *)(image + info->list);
  for (u32 i = 0; i != all->count; ++i) {
    const catchable *c = (const catchable *)(image + all->items[i]);
    const type *t = (const type *)(image + c->type);
    if (t != w->of && !same(t->name, w->of->name)) continue;
    if ((c->flags & by_reference_only) && !(w->flags & is_reference)) continue;
    return c;
  }
  return nullptr;
}

inline word number(const unsigned char *&p) noexcept {
  word v = 0;
  for (int shift = 0;; shift += 7) {
    unsigned char b = *p++;
    v |= (word)(b & 127) << shift;
    if (b < 128) return v;
  }
}

/* The entry of the table for the call an exception came out of. */
struct place {
  word start, pad;
  const unsigned char *actions;
  const wanted *const *types;

  bool find(const dispatch *d) noexcept {
    start = d->image + *d->function;
    pad = 0;
    actions = nullptr;
    types = nullptr;
    const unsigned char *p = d->table;
    if (*p++ != 255) return false;
    if (*p++ != 255) {
      word far = number(p);
      types = (const wanted *const *)(p + far);
    }
    ++p;
    word size = number(p);
    const unsigned char *records = p + size;
    word at = d->pc - 1 - start;
    while (p < records) {
      word from = number(p), length = number(p), to = number(p), action = number(p);
      if (at < from) return false;
      if (at - from >= length) continue;
      if (!to) return false;
      pad = start + to;
      if (action) actions = records + action - 1;
      return true;
    }
    return false;
  }
  /* The next filter; 0: something is to be destroyed. */
  bool next(int &filter) noexcept {
    if (!actions) return false;
    filter = (int)number(actions);
    actions = *actions ? actions + 1 : nullptr;
    return true;
  }
};

/* Moves the object of an exception that others have thrown into memory of its own. */
inline void copy(flight *f) noexcept {
  void *to = f + 1;
  void *from = (void *)f->r.info[1];
  const catchable *c = (const catchable *)(f->image + ((const catchables *)(f->image + f->info->list))->items[0]);
  if (c->copy) {
    if (c->flags & has_virtual_base) ((void (*)(void *, void *, int) noexcept)(f->image + c->copy))(to, from, 1);
    else ((void (*)(void *, void *) noexcept)(f->image + c->copy))(to, from);
    if (f->info->destroy) ((void (*)(void *) noexcept)(f->image + f->info->destroy))(from);
  } else {
    for (u32 i = 0; i != c->size; ++i) ((volatile char *)to)[i] = ((const char *)from)[i];
  }
  f->r.info[1] = (word)to;
  f->copied = 1;
}

inline flight *make(word size) noexcept {
  flight *f = (flight *)__sig_eh_take(__sig_eh_heap(), 0, sizeof(flight) + size);
  if (!f) __sig_eh_stop();
  f->selector = 0;
  f->handlers = 0;
  f->flying = 0;
  f->copied = 0;
  f->mark[0] = cookie;
  f->mark[1] = (word)f;
  return f;
}

} // namespace __sig_eh

extern "C" {

inline void *__sig_eh_allocate(__sig_eh::word size) noexcept {
  __sig_eh::flight *f = __sig_eh::make(size);
  f->copied = 1;
  return f + 1;
}
/* The object in it was never complete. */
inline void __sig_eh_free(void *object) noexcept {
  __sig_eh::flight *f = (__sig_eh::flight *)object - 1;
  f->mark[0] = 0;
  __sig_eh::__sig_eh_give(__sig_eh::__sig_eh_heap(), 0, f);
}

inline void *__sig_eh_part(__sig_eh::flight *f) noexcept { return f->part; }

inline void *__sig_eh_begin(__sig_eh::flight *f) noexcept {
  using namespace __sig_eh;
  --*__sig_eh_passing();
  f->flying = 0;
  if (f->handlers++ == 0) {
    f->before[0] = *__sig_eh_current();
    f->before[1] = *__sig_eh_context();
  }
  f->r.flags = 1;
  *__sig_eh_current() = &f->r;
  *__sig_eh_context() = (void *)no_context;
  return f->part;
}
inline void __sig_eh_end() noexcept {
  using namespace __sig_eh;
  flight *f = of_record(*__sig_eh_current());
  if (--f->handlers != 0) return;
  *__sig_eh_current() = f->before[0];
  *__sig_eh_context() = f->before[1];
  if (f->flying) return;
  if (f->info->destroy) ((void (*)(void *) noexcept)(f->image + f->info->destroy))(f + 1);
  __sig_eh_free(f + 1);
}

[[noreturn]] inline void __sig_eh_rethrow() { __sig_eh::__sig_eh_raise(nullptr, nullptr); }

/* EXCEPTION_ROUTINE. It gives 1: the search goes on. */
inline int __sig_eh_personality(__sig_eh::record *r, __sig_eh::word frame, void *context, __sig_eh::dispatch *d) noexcept {
  using namespace __sig_eh;
  const u32 flags = r->flags;
  bool known = r->code == cxx_code && r->count >= 4 && r->info[0] >= 0x19930520 && r->info[0] <= 0x19930522;
  if (known && !r->info[2]) {
    /* `throw;` */
    r = (record *)*__sig_eh_current();
    known = r && r->code == cxx_code && r->count >= 4 && r->info[2];
  }
  flight *f = known ? owner(r->info[1]) : nullptr;
  if (f) f->flying = 1;

  if (flags & 0x20) {
    /* The stack ends here now. Others than this function jump here as well: longjmp. */
    if (!known) return 1;
    f = of_record(r);
    if (!f->copied) copy(f);
    void *object = f + 1;
    if (f->pointer) {
      void *p = *(void **)object;
      f->part = p && f->how ? part_of(p, f->how) : p;
    } else f->part = f->how ? part_of(object, f->how) : object;
    ++*__sig_eh_passing();
    return 1;
  }

  place here;
  if (!here.find(d)) return 1;
  int filter = 0;
  if (flags & 0x46) {
    /* It passes: what the function has must go. */
    bool any = !here.actions;
    while (here.next(filter)) any = any || filter == 0;
    if (!any) return 1;
    run x = {};
    const char *c = d->context;
#if defined(_M_ARM64)
    word room = *(const word *)(c + 0xf0) - *(const word *)(c + 0x100);
#else
    word room = *(const word *)(c + 0xa0) - *(const word *)(c + 0x98);
#endif
    ++*__sig_eh_passing();
    __sig_eh_run(&x, c, here.pad, room);
    --*__sig_eh_passing();
    return 1;
  }

  /* Structured exceptions are not for `catch (...)`. */
  if (!known) return 1;
  const thrown *info = (const thrown *)r->info[2];
  const word image = r->info[3];
  while (here.next(filter)) {
    if (filter == 0) continue;
    const wanted *w = here.types[-filter];
    const catchable *how = nullptr;
    if (w && !(how = fits(image, info, w))) continue;
    if (!f) f = make(((const catchable *)(image + ((const catchables *)(image + info->list))->items[0]))->size);
    f->selector = filter;
    f->how = how;
    f->pointer = w && (w->flags & is_pointer);
    f->image = image;
    f->info = info;
    if (r != &f->r) f->r = *r;
    f->r.next = nullptr;
    f->r.flags = 1;
    f->flying = 1;
    __sig_eh_unwind(frame, here.pad, &f->r, f, context, d->history);
  }
  return 1;
}

} // extern "C"

#if defined(_M_ARM64)
__asm__(
  "\t.section .text$__sig_eh_run,\"xr\",discard,__sig_eh_run\n\t.globl __sig_eh_run\n\t.p2align 2\n__sig_eh_run:\n"
  "\tsub sp, sp, #176\n"
  "\tstp x19, x20, [sp]\n\tstp x21, x22, [sp, #16]\n\tstp x23, x24, [sp, #32]\n\tstp x25, x26, [sp, #48]\n\tstp x27, x28, [sp, #64]\n\tstp x29, x30, [sp, #80]\n"
  "\tstp d8, d9, [sp, #96]\n\tstp d10, d11, [sp, #112]\n\tstp d12, d13, [sp, #128]\n\tstp d14, d15, [sp, #144]\n"
  "\tmov x9, sp\n\tstr x9, [x0, #8]\n"
  "\tadd x3, x3, #79\n\tand x3, x3, #0xfffffffffffffff0\n"
  "1:\tcmp x3, #4096\n\tb.lo 2f\n\tsub sp, sp, #4096\n\tldr xzr, [sp]\n\tsub x3, x3, #4096\n\tb 1b\n2:\tsub sp, sp, x3\n"
  "\tldp x19, x20, [x1, #160]\n\tldp x21, x22, [x1, #176]\n\tldp x23, x24, [x1, #192]\n\tldp x25, x26, [x1, #208]\n\tldp x27, x28, [x1, #224]\n\tldr x29, [x1, #240]\n"
  "\tldr d8, [x1, #400]\n\tldr d9, [x1, #416]\n\tldr d10, [x1, #432]\n\tldr d11, [x1, #448]\n\tldr d12, [x1, #464]\n\tldr d13, [x1, #480]\n\tldr d14, [x1, #496]\n\tldr d15, [x1, #512]\n"
  "\tbr x2\n"
  "\t.section .text$__sig_eh_resume,\"xr\",discard,__sig_eh_resume\n\t.globl __sig_eh_resume\n\t.p2align 2\n__sig_eh_resume:\n"
  "\tldr x9, [x0, #8]\n\tmov sp, x9\n"
  "\tldp x19, x20, [sp]\n\tldp x21, x22, [sp, #16]\n\tldp x23, x24, [sp, #32]\n\tldp x25, x26, [sp, #48]\n\tldp x27, x28, [sp, #64]\n\tldp x29, x30, [sp, #80]\n"
  "\tldp d8, d9, [sp, #96]\n\tldp d10, d11, [sp, #112]\n\tldp d12, d13, [sp, #128]\n\tldp d14, d15, [sp, #144]\n"
  "\tadd sp, sp, #176\n\tret\n"
  "\t.text\n");
#else
__asm__(
  "\t.section .text$__sig_eh_run,\"xr\",discard,__sig_eh_run\n\t.globl __sig_eh_run\n\t.p2align 4\n__sig_eh_run:\n"
  "\tpushq %rbp\n\tpushq %rbx\n\tpushq %rsi\n\tpushq %rdi\n\tpushq %r12\n\tpushq %r13\n\tpushq %r14\n\tpushq %r15\n\tsubq $168, %rsp\n"
  "\tmovups %xmm6, (%rsp)\n\tmovups %xmm7, 16(%rsp)\n\tmovups %xmm8, 32(%rsp)\n\tmovups %xmm9, 48(%rsp)\n\tmovups %xmm10, 64(%rsp)\n"
  "\tmovups %xmm11, 80(%rsp)\n\tmovups %xmm12, 96(%rsp)\n\tmovups %xmm13, 112(%rsp)\n\tmovups %xmm14, 128(%rsp)\n\tmovups %xmm15, 144(%rsp)\n"
  "\tmovq %rsp, 8(%rcx)\n"
  "\taddq $79, %r9\n\tandq $-16, %r9\n"
  "1:\tcmpq $4096, %r9\n\tjb 2f\n\tsubq $4096, %rsp\n\torq $0, (%rsp)\n\tsubq $4096, %r9\n\tjmp 1b\n2:\tsubq %r9, %rsp\n"
  "\tmovq %rcx, %rax\n"
  "\tmovq 144(%rdx), %rbx\n\tmovq 160(%rdx), %rbp\n\tmovq 168(%rdx), %rsi\n\tmovq 176(%rdx), %rdi\n\tmovq 216(%rdx), %r12\n\tmovq 224(%rdx), %r13\n\tmovq 232(%rdx), %r14\n\tmovq 240(%rdx), %r15\n"
  "\tmovups 512(%rdx), %xmm6\n\tmovups 528(%rdx), %xmm7\n\tmovups 544(%rdx), %xmm8\n\tmovups 560(%rdx), %xmm9\n\tmovups 576(%rdx), %xmm10\n"
  "\tmovups 592(%rdx), %xmm11\n\tmovups 608(%rdx), %xmm12\n\tmovups 624(%rdx), %xmm13\n\tmovups 640(%rdx), %xmm14\n\tmovups 656(%rdx), %xmm15\n"
  "\tjmpq *%r8\n"
  "\t.section .text$__sig_eh_resume,\"xr\",discard,__sig_eh_resume\n\t.globl __sig_eh_resume\n\t.p2align 4\n__sig_eh_resume:\n"
  "\tmovq 8(%rcx), %rsp\n"
  "\tmovups (%rsp), %xmm6\n\tmovups 16(%rsp), %xmm7\n\tmovups 32(%rsp), %xmm8\n\tmovups 48(%rsp), %xmm9\n\tmovups 64(%rsp), %xmm10\n"
  "\tmovups 80(%rsp), %xmm11\n\tmovups 96(%rsp), %xmm12\n\tmovups 112(%rsp), %xmm13\n\tmovups 128(%rsp), %xmm14\n\tmovups 144(%rsp), %xmm15\n"
  "\taddq $168, %rsp\n\tpopq %r15\n\tpopq %r14\n\tpopq %r13\n\tpopq %r12\n\tpopq %rdi\n\tpopq %rsi\n\tpopq %rbx\n\tpopq %rbp\n\tretq\n"
  "\t.text\n");
#endif

#endif
