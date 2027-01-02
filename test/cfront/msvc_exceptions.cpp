// Exceptions of C++ for Visual C++, to be run on Windows with its libraries installed:
//
//     sig c++ -nostdlib++ -target x86_64-windows-msvc test/cfront/msvc_exceptions.cpp -o e.exe && e.exe
//     (the same with -O2, and with aarch64-windows-msvc; -nostdlib++: with the library of Visual C++, not the bundled libc++)
//
// It prints "ok" and returns 0; otherwise the number of the first check that failed.
#include <exception>
#include <functional>
#include <new>
#include <stdexcept>
#include <stdio.h>
#include <string>
#include <vector>

static int alive, steps;
struct Counted {
  int n;
  Counted(int n) : n(n) { ++alive; }
  Counted(const Counted &o) : n(o.n) { ++alive; }
  ~Counted() { --alive; }
};
struct Left { virtual ~Left() {} int l = 1; };
struct Right { virtual ~Right() {} int r = 2; };
struct Both : Left, virtual Right { Counted c{3}; };
struct Pair : Left, virtual Right {};
struct Step { int k; ~Step() { steps = steps * 10 + k; } };

__declspec(noinline) void deep(int n, int what) {
  Step s{n};
  if (n > 1) return deep(n - 1, what);
  switch (what) {
    case 0: throw 7;
    case 1: throw Both();
    case 2: { static const int x = 5; throw &x; }
    case 3: { static Pair p; throw &p; }
    case 4: throw std::runtime_error("a text that does not fit into the string itself");
    case 5: throw std::function<int(int)>([n](int k) { return n + k; });
    case 6: { std::vector<int> v; (void)v.at(3); break; }
    case 7: { std::string text("abc"); (void)text.substr(9); break; }
  }
}
struct Inner { ~Inner() { try { deep(1, 0); } catch (int) { ++steps; } } };

static int check(int k) {
  steps = 0;
  switch (k) {
    case 1: try { deep(3, 0); } catch (long) { return 0; } catch (int n) { return n == 7 && steps == 123; } break;
    case 2: try { deep(1, 1); } catch (const Right &r) { return r.r == 2 && alive == 1; } break;
    case 3: return alive == 0;
    case 4: try { deep(1, 2); } catch (int *) { return 0; } catch (const int *p) { return *p == 5; } break;
    case 5: try { deep(1, 3); } catch (Right *p) { return p->r == 2; } break;
    case 6: try { deep(1, 3); } catch (const void *p) { return p != nullptr; } break;
    case 7: try { deep(2, 4); } catch (const std::exception &e) { return std::string(e.what()).size() == 47; } break;
    case 8: try { deep(1, 5); } catch (std::function<int(int)> &f) { return f(4) == 5; } break;
    case 9: try { deep(2, 6); } catch (std::out_of_range &) { return steps == 12; } break;
    case 10: try { deep(1, 7); } catch (std::logic_error &) { return 1; } break;
    case 11:
      try {
        try { deep(1, 1); } catch (Both &b) { b.l = 9; throw; }
      } catch (Left &l) { return l.l == 9 && alive == 1; }
      break;
    case 12: return alive == 0 && !std::current_exception();
    case 13: {
      std::exception_ptr p;
      try { deep(1, 0); } catch (...) { p = std::current_exception(); }
      try { std::rethrow_exception(p); } catch (int n) { return n == 7 && !std::uncaught_exceptions(); }
      break;
    }
    case 14: try { Inner i; deep(2, 0); } catch (int) { return steps == 122; } break;
    case 15: try { throw Counted(4); } catch (Counted c) { return c.n == 4 && alive == 2; } break;
    case 16:
      try { deep(1, 0); } catch (int) {
        try { throw; } catch (...) { }
        try { throw 'c'; } catch (char) { }
        try { throw; } catch (int n) { return n == 7; }
      }
      break;
    case 17: {
      struct Bad { Counted a{1}; Bad() { throw 2; } };
      try { delete[] new Bad[3]; } catch (int) { return alive == 0; }
      break;
    }
    case 18: try { (void)new char[~(size_t)0 >> 2]; } catch (std::bad_alloc &) { return 1; } break;
  }
  return 0;
}

int main() {
  for (int k = 1; k <= 18; k++) if (!check(k)) { printf("check %d failed (steps %d, alive %d)\n", k, steps, alive); return k; }
  puts("ok");
  return 0;
}
