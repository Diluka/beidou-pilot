# Invoked from the repository root. Both suites use exactly the pinned Lua sources.
BUILD := tmp/bot-test-build
OBJ := $(BUILD)/objects
LUA := third_party/lua
RUNTIME := shared/lua-runtime
LIB := $(filter-out $(addprefix $(LUA)/,lua.c luac.c onelua.c ltests.c),$(wildcard $(LUA)/*.c))
OBJECTS := $(patsubst $(LUA)/%.c,$(OBJ)/%.o,$(LIB))
HOST := $(addprefix $(OBJ)/,mock_client.o TickRuntime.o Observation.o)

.PHONY: all
all: $(BUILD)/lua $(BUILD)/mock-client

$(BUILD)/lua: $(OBJ)/lua.o $(OBJECTS)
	$(CC) $^ -lm -ldl -o $@

$(BUILD)/mock-client: $(HOST) $(OBJECTS)
	$(CXX) $^ -Wl,--wrap=fopen64,--wrap=rename,--wrap=remove,--wrap=time -lm -ldl -o $@

$(OBJ):
	mkdir -p $@

$(OBJ)/%.o: $(LUA)/%.c bot/test/Makefile | $(OBJ)
	$(CC) -DLUA_USE_LINUX -O2 -MMD -MP -c $< -o $@

vpath %.cpp bot/test $(RUNTIME)
$(OBJ)/%.o: %.cpp bot/test/Makefile | $(OBJ)
	$(CXX) -std=c++20 -O1 -Wall -Wextra -I$(LUA) -I$(RUNTIME) -Ibeidou-ijl15/ezorsia -MMD -MP -c $< -o $@

-include $(wildcard $(OBJ)/*.d)
