cmake_minimum_required(VERSION 3.14)
project(zzdds_hello_world_c_example C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

find_package(ZZDDS REQUIRED)

# Override the compiler independently of the installed zzdds plugin.
if(NOT DEFINED ZIDL_EXECUTABLE)
    set(ZIDL_EXECUTABLE "${ZZDDS_ZIDL_EXECUTABLE}")
endif()

set(GENERATED_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_DIR}")

set(HELLO_WORLD_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/hello_world.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/hello_world.h" "${GENERATED_DIR}/hello_world_cdr.c"
    "${GENERATED_DIR}/hello_world_zzdds.h" "${GENERATED_DIR}/hello_world_zzdds.c"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b c --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${HELLO_WORLD_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${HELLO_WORLD_IDL}"
    COMMENT "Generating HelloWorld TypeSupport from hello_world.idl"
    VERBATIM
)
add_custom_target(generate_hello_world_types DEPENDS ${TOPIC_FILES})

add_library(hello_world_types STATIC "${GENERATED_DIR}/hello_world_cdr.c" "${GENERATED_DIR}/hello_world_zzdds.c")
add_dependencies(hello_world_types generate_hello_world_types)
target_include_directories(hello_world_types PUBLIC "${GENERATED_DIR}")
target_link_libraries(hello_world_types PUBLIC ZZDDS::zzdds)

# Distinct target names from shape/custom-allocator's publisher/subscriber,
# per docs/design/shape-reference-app.md's naming convention.
add_executable(hello_world_pub src/publisher.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(hello_world_pub PRIVATE /STACK:8388608)
endif()
target_link_libraries(hello_world_pub PRIVATE hello_world_types ZZDDS::zzdds)

add_executable(hello_world_sub src/subscriber.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(hello_world_sub PRIVATE /STACK:8388608)
endif()
target_link_libraries(hello_world_sub PRIVATE hello_world_types ZZDDS::zzdds)
