#include <stdio.h>
/* C 主体：extern 调墨语言导出 fn —— 一个二进制两种语言 */
extern long mo_add(long, long);
extern long mo_fib(long);
int main(void) {
    printf("C: mo_add(2,3)=%ld mo_fib(10)=%ld\n", mo_add(2, 3), mo_fib(10));
    return 0;
}
