#pragma once
#include <map>
#include <sstream>
#include <string>

namespace ChatShortcuts {
inline std::string Lower(std::string value) {
    for (char& c : value)
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    return value;
}

inline bool Resolve(const std::string& config, const std::string& verb, std::string& action) {
    for (std::size_t i = 0; i < config.size();) {
        const auto c = static_cast<unsigned char>(config[i]);
        if (c < 0x80) {
            if (c == 0) return false;
            ++i;
            continue;
        }
        unsigned length = c >= 0xc2 && c <= 0xdf ? 2 : c >= 0xe0 && c <= 0xef ? 3 : c >= 0xf0 && c <= 0xf4 ? 4 : 0;
        if (!length || i + length > config.size()) return false;
        const auto next = static_cast<unsigned char>(config[i + 1]);
        if ((c == 0xe0 && next < 0xa0) || (c == 0xed && next >= 0xa0) || (c == 0xf0 && next < 0x90)
            || (c == 0xf4 && next >= 0x90))
            return false;
        for (unsigned j = 1; j < length; ++j)
            if ((static_cast<unsigned char>(config[i + j]) & 0xc0) != 0x80) return false;
        i += length;
    }
    std::map<std::string, std::string> aliases;
    const std::pair<const char*, const char*> defaults[] = {
        {u8"位置", "where"},   {"where", "where"},     {u8"状态", "status"}, {"status", "status"},
        {"state", "status"},   {u8"帮助", "help"},     {"help", "help"},     {u8"任务", "quest"},
        {"task", "quest"},     {"quest", "quest"},     {u8"技能", "skills"}, {"skill", "skills"},
        {"skills", "skills"},  {u8"补给", "supply"},   {"supply", "supply"}, {"restock", "supply"},
        {u8"频道", "channel"}, {"channel", "channel"}, {u8"过来", "summon"}, {"come", "summon"},
        {"summon", "summon"},  {u8"跟随", "follow"},   {"follow", "follow"}, {u8"打猎", "hunt"},
        {"hunt", "hunt"},      {u8"停止", "stop"},     {u8"停下", "stop"},   {"stop", "stop"},
        {"stay", "stop"},      {u8"复活", "revive"}};
    std::map<std::string, bool> actions;
    for (const auto& entry : defaults) {
        aliases[entry.first] = entry.second;
        actions[entry.second] = true;
    }
    std::map<std::string, bool> configured, supplied;
    const auto start = config.compare(0, 3, "\xef\xbb\xbf") == 0 ? 3 : 0;
    std::istringstream lines(config.substr(start));
    std::string line;
    while (std::getline(lines, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty() || line[0] == '#') continue;
        const auto equal = line.find('=');
        if (equal == std::string::npos || !actions.count(line.substr(0, equal)) || configured[line.substr(0, equal)])
            return false;
        const std::string id = line.substr(0, equal);
        configured[id] = true;
        std::istringstream names(line.substr(equal + 1));
        std::string name;
        if (line.size() == equal + 1 || line.back() == ',') return false;
        while (std::getline(names, name, ',')) {
            if (name.empty() || name.find_first_of(" \t\r\n=#") != std::string::npos) return false;
            name = Lower(name);
            if (supplied[name] || (aliases.count(name) && aliases[name] != id)) return false;
            supplied[name] = true;
            aliases[name] = id;
        }
    }
    const auto found = aliases.find(Lower(verb));
    action = found == aliases.end() ? "" : found->second;
    return true;
}
}
