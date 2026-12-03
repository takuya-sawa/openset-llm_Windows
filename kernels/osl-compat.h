// osl-compat.h: the OS calls the kernels need that differ between Linux and Windows (llvm-mingw / clang).
// aligned_alloc is not in the Windows CRT: memory from _aligned_malloc must go back through _aligned_free, so the
// kernels allocate and free their aligned buffers only through these two.
// Mutexes: ggml-cpu.c brings its own pthread_t shim on Windows, which clashes with <pthread.h>; the kernels' static
// mutexes are SRW locks there (statically initialised like PTHREAD_MUTEX_INITIALIZER).
#pragma once
#include <stdlib.h>
#if defined(_WIN32)
#include <malloc.h>
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
static inline void * osl_aligned_alloc(size_t align, size_t size) { return _aligned_malloc(size, align); }
static inline void   osl_aligned_free(void * p) { _aligned_free(p); }
typedef SRWLOCK osl_mutex_t;
#define OSL_MUTEX_INITIALIZER SRWLOCK_INIT
static inline void osl_mutex_lock(osl_mutex_t * m)   { AcquireSRWLockExclusive(m); }
static inline void osl_mutex_unlock(osl_mutex_t * m) { ReleaseSRWLockExclusive(m); }
static inline double osl_now(void) {   // monotonic seconds (winpthreads' clock_gettime is not linked into the CPU variant DLLs)
    LARGE_INTEGER f, c; QueryPerformanceFrequency(&f); QueryPerformanceCounter(&c);
    return (double) c.QuadPart / (double) f.QuadPart;
}
#else
#include <pthread.h>
#include <time.h>
static inline void * osl_aligned_alloc(size_t align, size_t size) { return aligned_alloc(align, size); }
static inline void   osl_aligned_free(void * p) { free(p); }
typedef pthread_mutex_t osl_mutex_t;
#define OSL_MUTEX_INITIALIZER PTHREAD_MUTEX_INITIALIZER
static inline void osl_mutex_lock(osl_mutex_t * m)   { pthread_mutex_lock(m); }
static inline void osl_mutex_unlock(osl_mutex_t * m) { pthread_mutex_unlock(m); }
static inline double osl_now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
#endif
