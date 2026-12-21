objects_2022 = build/main.o build/brainfuck.o build/read_file.o
objects_2026 = build/main.o build/brainfuck-2026.o build/read_file.o
.PHONY: all clean

all: brainfuck-2022 brainfuck-2026

# the original bytecode interpreter (brainfuck.s)
brainfuck-2022: $(objects_2022)
	$(CC) -no-pie -o "$@" $^

# the same programme, but compiling to native machine code (brainfuck-2026.s)
brainfuck-2026: $(objects_2026)
	$(CC) -no-pie -o "$@" $^

build:
	mkdir build

build/%.o: %.s | build
	$(CC) -no-pie -c -o "$@" "$<"

clean:
	rm -rf brainfuck-2022 brainfuck-2026 build
