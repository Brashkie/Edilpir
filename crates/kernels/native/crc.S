/* CRC-32 de PNG y de los proyectos, con la multiplicación sin acarreo de x86-64.
 *
 * Un CRC es el resto de dividir los datos, vistos como un polinomio, entre otro.
 * Aquí se pliegan 64 bytes en cada vuelta: multiplicar un bloque por x^n mod P lo
 * lleva n bits más adelante, donde se suma al siguiente sin cambiar el resto. Lo
 * que queda al final se reduce con el método de Barrett.
 *
 * Se elige al ejecutar: `edilpir_crc_ready` dice si el procesador puede. Solo usa
 * registros que en Windows y en los demás sistemas no hay que conservar. */

#ifdef __APPLE__
#define NAME(x) _##x
#else
#define NAME(x) x
#endif

/* Argumentos: CRC anterior, datos y tamaño. */
#ifdef _WIN32
#define SUM ecx
#define DATA rdx
#define SIZE r8
#else
#define SUM edi
#define DATA rsi
#define SIZE rdx
#endif

.intel_syntax noprefix
.text

.globl NAME(edilpir_crc_ready)
.p2align 4
NAME(edilpir_crc_ready):
    mov r9, rbx                 /* cpuid lo pisa y hay que conservarlo */
    mov eax, 1
    xor ecx, ecx
    cpuid
    mov rbx, r9
    mov eax, ecx
    shr eax, 1                  /* bit 1: PCLMULQDQ */
    and eax, 1
    ret

/* Adelanta un acumulador lo que diga xmm0 y le suma 16 bytes. */
.macro fold sum, offset
    movdqa xmm5, \sum
    pclmulqdq xmm5, xmm0, 0x00
    pclmulqdq \sum, xmm0, 0x11
    pxor \sum, xmm5
    movdqu xmm5, [DATA + \offset]
    pxor \sum, xmm5
.endm

/* Adelanta xmm1 128 bits y le suma otro acumulador. */
.macro join other
    movdqa xmm5, xmm1
    pclmulqdq xmm5, xmm0, 0x00
    pclmulqdq xmm1, xmm0, 0x11
    pxor xmm1, xmm5
    pxor xmm1, \other
.endm

/* El tamaño es múltiplo de 16 y al menos 64. Sin las inversiones de bits del
 * principio y del final, que son cosa de quien llama. */
.globl NAME(edilpir_crc_fold)
.p2align 4
NAME(edilpir_crc_fold):
    movdqu xmm1, [DATA]
    movdqu xmm2, [DATA + 16]
    movdqu xmm3, [DATA + 32]
    movdqu xmm4, [DATA + 48]
    movd xmm0, SUM
    pxor xmm1, xmm0
    movdqa xmm0, [rip + by_512]
    add DATA, 64
    sub SIZE, 64
    jmp 2f
.p2align 4
1:  fold xmm1, 0
    fold xmm2, 16
    fold xmm3, 32
    fold xmm4, 48
    add DATA, 64
2:  sub SIZE, 64
    jae 1b
    add SIZE, 64

    movdqa xmm0, [rip + by_128]
    join xmm2
    join xmm3
    join xmm4
    jmp 4f
3:  fold xmm1, 0
    add DATA, 16
4:  sub SIZE, 16
    jae 3b

    /* De 128 bits a 64. */
    movdqa xmm3, [rip + low_halves]
    movdqa xmm2, xmm1
    pclmulqdq xmm2, xmm0, 0x10
    psrldq xmm1, 8
    pxor xmm1, xmm2
    movdqa xmm2, xmm1
    psrldq xmm2, 4
    pand xmm1, xmm3
    pclmulqdq xmm1, [rip + by_64], 0x00
    pxor xmm1, xmm2
    /* Y de 64 a 32. */
    movdqa xmm0, [rip + barrett]
    movdqa xmm2, xmm1
    pand xmm2, xmm3
    pclmulqdq xmm2, xmm0, 0x10
    pand xmm2, xmm3
    pclmulqdq xmm2, xmm0, 0x00
    pxor xmm1, xmm2
    psrldq xmm1, 4
    movd eax, xmm1
    ret

#if defined(_WIN32)
.section .rdata,"dr"
#elif defined(__APPLE__)
.section __TEXT,__const
#else
.section .rodata
#endif
.p2align 4
by_512:     .quad 0x0154442bd4, 0x01c6e41596
by_128:     .quad 0x01751997d0, 0x00ccaa009e
by_64:      .quad 0x0163cd6124, 0
barrett:    .quad 0x01db710641, 0x01f7011641
low_halves: .long 0xffffffff, 0, 0xffffffff, 0

#if defined(__linux__)
.section .note.GNU-stack,"",@progbits
#endif
