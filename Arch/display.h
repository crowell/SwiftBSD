// Included from platform.h. Graphics targets alone link Arch/display.S.
word display_frame(void);
word display_dma(void);
void display_select(unsigned short selector);
unsigned char display_next(void);
void display_submit(void);
unsigned int display_status(void);
#ifdef __x86_64__
word display_key(void);
word display_pointer_enable(void);
word display_pointer(void);
#endif
