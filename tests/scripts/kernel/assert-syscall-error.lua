-- This file was generated with AI

function assert_syscall_error(operation, expected, call, ...)
    local ok, message = pcall(call, ...)
    local prefix = "ashet." .. operation .. ": " .. expected .. " ("
    assert(not ok and tostring(message):sub(1, #prefix) == prefix,
        operation .. " expected " .. expected .. ", got " .. (ok and "success" or tostring(message)))
end
