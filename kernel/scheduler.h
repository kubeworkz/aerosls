#ifndef SCHEDULER_H
#define SCHEDULER_H

#include <stdint.h>

#define MAX_TASKS 64

enum TaskState {
    TASK_READY,
    TASK_RUNNING,
    TASK_BLOCKED,
    TASK_CRASHED    // service fault-isolation: task halted but descriptor preserved
};

struct TaskContext {
    // Layout must perfectly match the push/pop sequence in the interrupt stub
    uint64_t r15, r14, r13, r12, r11, r10, r9, r8;
    uint64_t rbp, rdi, rsi, rdx, rcx, rbx, rax;
    uint64_t rip, cs, rflags, rsp, ss; 
};

/* Kernel threads registered in task_table have no stack of their own:
 * spawn_kernel_thread() stores the registration but the service loop
 * invokes the entry point directly. The old unused 4 KiB stack[] field
 * was removed so it cannot be mistaken for a usable kernel stack. */
struct Task {
    uint32_t id;
    enum TaskState state;
    uint64_t blocked_on_vaddr; // The SLS address this thread is waiting for
    uint64_t rsp;               // Saved stack pointer value
};

void init_scheduler(void);
void kernel_yield_scheduler(void);
void block_thread_on_object(uint32_t thread_id, uint64_t vaddr);
void wakeup_threads_blocked_on_object(uint64_t vaddr);
uint32_t kernel_get_current_thread_id(void);
uint32_t spawn_kernel_thread(void (*fn)(void), uint32_t task_id);

#endif