---@meta

test = {}
test.assert = {}
test.assert.screen = {}
test.screen = {}
test.input = {}
test.input.mouse = {}

---Sleeps for a duration such as "100ms" or waits for a literal console substring.
---@param duration_or_text string
function test.wait(duration_or_text) end

---Waits for a literal console substring, including text that looks like a duration.
---@param text string
function test.wait_console(text) end

---Asserts that the current console output since the last barrier contains the substring.
---@param text string
function test.assert.console(text) end

---Moves the console assertion cursor past the currently visible output.
function test.barrier() end

---Selects the keyboard layout used to translate text input.
---@param name "de"|"pl"
function test.keymap(name) end

---Saves an opaque .abm or .gif screenshot inside the run directory.
---@param path string
function test.screen.capture(path) end

---Checks for an exact match anywhere on screen using an opaque .abm or .gif relative to the entry script.
---Searches left to right, then top to bottom. Fails if the image is absent.
---@param path string
---@return integer x Zero-based left edge of the first match.
---@return integer y Zero-based top edge of the first match.
function test.assert.screen.contains(path) end

---Types literal strings and taps physical keys in argument order.
---@param first string|Ashet.Value.KeyUsageCode
---@param ... string|Ashet.Value.KeyUsageCode
function test.input.type(first, ...) end

---Moves the mouse by the given relative distance over the given duration.
---@param dx integer
---@param dy integer
---@param duration string
function test.input.mouse.move(dx, dy, duration) end

---Scrolls vertically, or horizontally and vertically. Positive steps go right and down.
---@overload fun(x: integer, y: integer)
---@param y integer
function test.input.mouse.scroll(y) end

---@param state "down"|"up"
function test.input.mouse.left(state) end

---@param state "down"|"up"
function test.input.mouse.middle(state) end

---@param state "down"|"up"
function test.input.mouse.right(state) end

test.input.mouse.lmb = test.input.mouse.left
test.input.mouse.mmb = test.input.mouse.middle
test.input.mouse.rmb = test.input.mouse.right
test.mouse = test.input.mouse
