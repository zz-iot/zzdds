cmake_minimum_required(VERSION 3.14)
project(zzdds_shape_c_example C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

# See c/waitset/CMakeLists.txt's matching option for the full rationale.
# Real concurrency here: timer thread + UDP receive thread + listener
# dispatch vs. the main loop.
option(SHAPE_SANITIZE_THREAD "Build with -fsanitize=thread (requires zzdds built with -Dsanitize-thread=true)" OFF)
if(SHAPE_SANITIZE_THREAD)
    add_compile_options(-fsanitize=thread -g -O1)
endif()

find_package(ZZDDS REQUIRED)

set(GENERATED_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_DIR}")

set(SHAPE_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/shape.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/shape.h" "${GENERATED_DIR}/shape_cdr.c"
    "${GENERATED_DIR}/shape_zzdds.h" "${GENERATED_DIR}/shape_zzdds.c"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZZDDS_ZIDL_EXECUTABLE}" -b c --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${SHAPE_IDL}"
    DEPENDS "${ZZDDS_ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${SHAPE_IDL}"
    COMMENT "Generating ShapeType TypeSupport from shape.idl"
    VERBATIM
)
add_custom_target(generate_shape_types DEPENDS ${TOPIC_FILES})

add_library(shape_types STATIC "${GENERATED_DIR}/shape_cdr.c" "${GENERATED_DIR}/shape_zzdds.c")
add_dependencies(shape_types generate_shape_types)
target_include_directories(shape_types PUBLIC "${GENERATED_DIR}")
target_link_libraries(shape_types PUBLIC ZZDDS::zzdds)

# One binary, -P/-S selects publisher/subscriber mode -- matches
# zig/shape's shape_main (itself matching dds-rtps's srcZig/shape_main.zig,
# the authoritative CLI/behavior spec) and the dds-rtps interop harness
# convention of one binary path handed to both roles.
add_executable(shape_main src/shape_main.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(shape_main PRIVATE /STACK:8388608)
endif()
target_link_libraries(shape_main PRIVATE shape_types ZZDDS::zzdds)
