ASM=vasm.vasmm68k-mot 
ASMFLAGS=-Fhunkexe -kick1hunks -nosym

all: demo

demo: main.s
	$(ASM) $(ASMFLAGS) -o demo main.s

run: demo
	flatpak run net.fsuae.FS-UAE run.fs-uae

clean:
	rm -f demo
