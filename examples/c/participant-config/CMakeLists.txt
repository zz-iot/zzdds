cmake_minimum_required(VERSION 3.14)
project(zzdds_participant_config_c_example C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

find_package(ZZDDS REQUIRED)

if(NOT DEFINED ZIDL_EXECUTABLE)
    set(ZIDL_EXECUTABLE "${ZZDDS_ZIDL_EXECUTABLE}")
endif()

set(GENERATED_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_DIR}")

set(CONFIG_PING_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/config_ping.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/config_ping.h" "${GENERATED_DIR}/config_ping_cdr.c"
    "${GENERATED_DIR}/config_ping_zzdds.h" "${GENERATED_DIR}/config_ping_zzdds.c"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b c --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${CONFIG_PING_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${CONFIG_PING_IDL}"
    COMMENT "Generating ConfigPing TypeSupport from config_ping.idl"
    VERBATIM
)
add_custom_target(generate_config_ping_types DEPENDS ${TOPIC_FILES})

add_library(config_ping_types STATIC "${GENERATED_DIR}/config_ping_cdr.c" "${GENERATED_DIR}/config_ping_zzdds.c")
add_dependencies(config_ping_types generate_config_ping_types)
target_include_directories(config_ping_types PUBLIC "${GENERATED_DIR}")
target_link_libraries(config_ping_types PUBLIC ZZDDS::zzdds)

add_executable(participant_config_pub src/publisher.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(participant_config_pub PRIVATE /STACK:8388608)
endif()
target_link_libraries(participant_config_pub PRIVATE config_ping_types ZZDDS::zzdds)

add_executable(participant_config_sub src/subscriber.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(participant_config_sub PRIVATE /STACK:8388608)
endif()
target_link_libraries(participant_config_sub PRIVATE config_ping_types ZZDDS::zzdds)
