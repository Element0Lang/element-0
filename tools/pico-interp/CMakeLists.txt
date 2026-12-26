cmake_minimum_required(VERSION 3.13)
set(PICO_BOARD pico2_w CACHE STRING "Pico board")
include(${PICO_SDK_PATH}/external/pico_sdk_import.cmake)
project(element0_interp_test C CXX ASM)
pico_sdk_init()

find_program(ZIG zig REQUIRED)
get_filename_component(ELEMENT0_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)
set(INTERP_OBJECT "${CMAKE_CURRENT_BINARY_DIR}/checks.o")
add_custom_command(
    OUTPUT "${INTERP_OBJECT}"
    COMMAND "${ZIG}" build-obj -OReleaseSmall -target thumb-freestanding-eabi
        -mcpu=cortex_m33 --dep elz
        "-Mroot=${CMAKE_CURRENT_SOURCE_DIR}/checks.zig"
        "-Melz=${ELEMENT0_ROOT}/src/lib.zig"
        "-femit-bin=${INTERP_OBJECT}"
    DEPENDS checks.zig "${ELEMENT0_ROOT}/src/lib.zig"
    VERBATIM
)
set_source_files_properties("${INTERP_OBJECT}" PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)
add_executable(interp_test main.c "${INTERP_OBJECT}")
target_link_libraries(interp_test pico_stdlib)
target_compile_definitions(interp_test PRIVATE PICO_STACK_SIZE=0x8000)

# Reserve extra stack for recursive parser/compiler frames.
pico_set_linker_script_var(interp_test RAM_LENGTH 0x78000)
pico_set_linker_script_var(interp_test SCRATCH_Y_ORIGIN 0x20078000)
pico_set_linker_script_var(interp_test SCRATCH_Y_LENGTH 0x8000)
pico_enable_stdio_usb(interp_test 1)
pico_enable_stdio_uart(interp_test 0)
pico_add_extra_outputs(interp_test)
