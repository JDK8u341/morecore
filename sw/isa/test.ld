OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS {
  . = 0x80200000;
  .text : { KEEP(*(.text.boot)) *(.text*) }
  .rodata : { *(.rodata*) }
  . = ALIGN(64);
  .data : { *(.sdata*) *(.data*) *(.bss*) *(.sbss*) . = ALIGN(4); LONG(0); }
  /DISCARD/ : { *(.eh_frame*) *(.comment) }
}
