local version = "v1.1.0"
script_author("Melvin Costra")
script_name("Realistic Drift")
script_description("Realistic Drift - это скрипт, созданный для более реалистичного и плавного дрифта в SA-MP. В основе лежит настройка хендлинга от Bob Santana.")
script_version(version)
script_url("https://github.com/melvin-costra/realistic-drift.git")

local mem = require "memory"
local keys = require "vkeys"
local ev = require "samp.events"
local imgui = require "mimgui"
local ffi = require "ffi"
local bit = require "bit"
local os = require "os"

function clamp(value, min, max)
    if value < min then return min end
    if value > max then return max end
    return value
end

function round(value)
    return math.floor(value + 0.5)
end

function toUint32(value)
    return value % 0x100000000
end

function mergeTables(...)
    local result = {}
    for _, source in ipairs({ ... }) do
        for key, value in pairs(source) do result[key] = value end
    end
    return result
end

function makeCodePatch(addr, patchBytes, expectedOriginal)
    local original, active = nil, false

    return function(state)
        if active == state then return end

        if state then
            original = {}
            for i = 1, math.max(#patchBytes, expectedOriginal and #expectedOriginal or 0) do
                original[i] = mem.getuint8(addr + i - 1, true)
            end

            if expectedOriginal then
                for i = 1, #expectedOriginal do
                    if original[i] ~= expectedOriginal[i] then
                        print(string.format("Patch 0x%X skipped: unexpected bytes", addr))
                        return
                    end
                end
            end
        end

        local bytes = state and patchBytes or original
        for i = 1, #patchBytes do
            mem.setuint8(addr + i - 1, bytes[i], true)
        end

        active = state
    end
end

function isInputBlocked()
    return sampIsChatInputActive()
        or sampIsDialogActive()
        or isSampfuncsConsoleActive()
        or isPauseMenuActive()
        or not isGameWindowForeground()
end

-- ============================================================================
-- Конфиг
-- ============================================================================

local CONFIG = {
    DIR = getWorkingDirectory() .. "\\config",
    MIGRATION = "01.12.2026",

    DEFAULT = {
        theme = "shibuya_rain",
        fov = 70,
        camera_height = 0,
        headlight_color = { r = 45, g = 45, b = 45 },
        strobe_mode = 1,
        visual_damage_disabled = false,
        wheel_width = { front = false, back = false },
        neon = {
            color1 = { r = 255, g = 0, b = 0 },
            color2 = { r = 0, g = 0, b = 255 },
            mode = 1,
            size = 0.50,
        },
    },
}
CONFIG.PATH = CONFIG.DIR .. "\\realistic_drift.json"

local window = imgui.new.bool(false)
local currentCar = {}
local keyListening = nil

function getDefaultConfig()
    local default = CONFIG.DEFAULT
    local neon = default.neon

    return {
        migration = CONFIG.MIGRATION,
        keys = {
            drift_toggle = { label = "Дрифт режим", value = keys.VK_LSHIFT },
            cruise_toggle = { label = "Круиз-контроль", value = keys.VK_C },
            neon_toggle = { label = "Установить / Убрать неоны", value = keys.VK_OEM_PLUS },
            strobe_toggle = { label = "Включить / Выключить стробы", value = keys.VK_L },
        },
        settings = {
            theme = default.theme,
            fov = default.fov,
            camera_height = default.camera_height,
            camera_mode = 1,
            hud = {
                mode = 1,
                drift = true,
                engine = true,
                speed = true,
                gear = true,
                strobes = true,
                neon = true,
                hp = true,
                no_dmg = true,
                pos_x = nil,
                pos_y = nil,
            },
        },
        tuning = {
            visual_damage_disabled = default.visual_damage_disabled,
            camber = {
                front = 0,
                back = 0,
            },
            width = {
                front = default.wheel_width.front,
                back = default.wheel_width.back,
            },
            headlight_color = {
                r = default.headlight_color.r,
                g = default.headlight_color.g,
                b = default.headlight_color.b,
            },
            strobe_mode = default.strobe_mode,
            neon = {
                color1 = { r = neon.color1.r, g = neon.color1.g, b = neon.color1.b },
                color2 = { r = neon.color2.r, g = neon.color2.g, b = neon.color2.b },
                mode = neon.mode,
                size = neon.size,
            },
        },
    }
end

function saveConfig(data)
    if not doesDirectoryExist(CONFIG.DIR) then createDirectory(CONFIG.DIR) end

    local f = io.open(CONFIG.PATH, "w")
    if not f then return end
    f:write(encodeJson(data))
    f:close()
end

function loadConfig()
    local f = io.open(CONFIG.PATH, "r")
    if f then
        local ok, data = pcall(decodeJson, f:read("*a"))
        f:close()
        if ok and type(data) == "table" and data.migration == CONFIG.MIGRATION then
            return data
        end
    end

    local data = getDefaultConfig()
    saveConfig(data)
    return data
end

local cfg = loadConfig()

-- ============================================================================
-- Профили авто (стоковый и дрифтовый хендлинг)
-- ============================================================================

local DRIFT = {
    enabled = false,
    AIR_RESISTANCE = {
        ADDR = 0x72DDD0,
        PATCH = {0x31, 0xC0, 0xC3},
    },
    GEARS = 5,
    NITRO_CONTROL = {
        ADDR = 0x6A3EA0,
        PATCH = {0xC2, 0x04, 0x00},
    },
    HYDRAULICS = {
        OFFSET = 0x38C,
        INSTALLED = 0x20000,
    },
    DEFAULTS = {
        mass = 3000.0,
        turn_mass = 5000.0,
        drag_mult = 4.8,
        centre_of_mass_x = 0.0,
        centre_of_mass_y = 0.0,
        centre_of_mass_z = -0.15,
        traction_multiplier = 0.60,
        traction_loss = 0.67,
        traction_bias = 0.48,
        max_velocity = 127.0,
        engine_acceleration = 175.0,
        engine_inertia = 5.0,
        drive_type = "R",
        brake_deceleration = 4.12,
        brake_bias = 0.48,
        steering_lock = 60.0,
        suspension_force_level = 0.80,
        suspension_damping_level = 1.0,
        suspension_high_spd_com_damp = 0.20,
        suspension_upper_limit = 0.35,
        suspension_bias = 0.45,
        suspension_anti_dive_multiplier = 0.24,
    },
}

local HOTRING = {
    name = "HOTRING",
    neon = { x = 0.9, y = 0.0, z = -0.6 },
    stock = {
        mass = 1600.0,
        turn_mass = 4500.0,
        drag_mult = 1.4,
        centre_of_mass_x = 0.0,
        centre_of_mass_y = 0.2,
        centre_of_mass_z = -0.4,
        traction_multiplier = 0.85,
        traction_loss = 0.8,
        traction_bias = 0.48,
        max_velocity = 220.0,
        engine_acceleration = 26.0,
        engine_inertia = 5.0,
        drive_type = "R",
        brake_deceleration = 10.0,
        brake_bias = 0.52,
        steering_lock = 30.0,
        suspension_force_level = 1.5,
        suspension_damping_level = 0.1,
        suspension_high_spd_com_damp = 10.0,
        suspension_upper_limit = 0.29,
        suspension_lower_limit = -0.16,
        suspension_bias = 0.6,
        suspension_anti_dive_multiplier = 0.4,
        seat_offset_distance = 0.2,
        collision_damage_multiplier = 0.56,
    },
    drift = {
        suspension_lower_limit = -0.14,
        turn_mass = 5790.0,
        traction_bias = 0.46,
        centre_of_mass_y = -0.312,
        centre_of_mass_z = -0.386,
    },
}

local CARS = {
    [402] = {
        name = "BUFFALO",
        neon = { x = 0.9, y = 0.0, z = -0.55 },
        stock = {
            mass = 1500.0,
            turn_mass = 4000.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.7,
            traction_loss = 0.9,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 28.0,
            engine_inertia = 5.0,
            drive_type = "R",
            brake_deceleration = 11.0,
            brake_bias = 0.45,
            steering_lock = 30.0,
            suspension_force_level = 1.2,
            suspension_damping_level = 0.12,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.24,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.4,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.5,
        },
        drift = {
            suspension_lower_limit = -0.18,
            turn_mass = 4870.0,
            traction_bias = 0.45,
            centre_of_mass_y = -0.152,
            centre_of_mass_z = -0.238,
        },
    },
    [405] = {
        name = "SENTINEL",
        neon = { x = 0.85, y = 0.0, z = -0.6 },
        stock = {
            mass = 1600.0,
            turn_mass = 4000.0,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.2,
            traction_multiplier = 0.65,
            traction_loss = 0.75,
            traction_bias = 0.5,
            max_velocity = 165.0,
            engine_acceleration = 24.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 10.0,
            brake_bias = 0.5,
            steering_lock = 27.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.08,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.2,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.2,
            collision_damage_multiplier = 0.56,
        },
        drift = {
            suspension_lower_limit = -0.16,
            turn_mass = 5230.0,
            traction_bias = 0.492,
            centre_of_mass_y = -0.147,
            centre_of_mass_z = -0.387,
        },
    },
    [415] = {
        name = "CHEETAH",
        neon = { x = 0.9, y = 0.0, z = -0.53 },
        stock = {
            mass = 1200.0,
            turn_mass = 3000.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = -0.2,
            centre_of_mass_z = -0.2,
            traction_multiplier = 0.8,
            traction_loss = 0.9,
            traction_bias = 0.5,
            max_velocity = 230.0,
            engine_acceleration = 30.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 11.1,
            brake_bias = 0.48,
            steering_lock = 35.0,
            suspension_force_level = 0.8,
            suspension_damping_level = 0.2,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.1,
            suspension_lower_limit = -0.15,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.6,
            seat_offset_distance = 0.4,
            collision_damage_multiplier = 0.54,
        },
        drift = {
            suspension_lower_limit = -0.13,
            turn_mass = 5390.0,
            traction_bias = 0.47,
            centre_of_mass_y = -0.16,
            centre_of_mass_z = -0.232,
        },
    },
    [426] = {
        name = "PREMIER",
        neon = { x = 0.92, y = 0.0, z = -0.46 },
        stock = {
            mass = 1600.0,
            turn_mass = 3921.3,
            drag_mult = 1.8,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = -0.4,
            centre_of_mass_z = 0.0,
            traction_multiplier = 0.75,
            traction_loss = 0.85,
            traction_bias = 0.52,
            max_velocity = 200.0,
            engine_acceleration = 22.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 10.0,
            brake_bias = 0.53,
            steering_lock = 35.0,
            suspension_force_level = 1.3,
            suspension_damping_level = 0.12,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.12,
            suspension_bias = 0.38,
            suspension_anti_dive_multiplier = 0.0,
            seat_offset_distance = 0.2,
            collision_damage_multiplier = 0.24,
        },
        drift = {
            suspension_lower_limit = -0.1,
            turn_mass = 5450.0,
            traction_bias = 0.474,
            centre_of_mass_y = -0.151,
            centre_of_mass_z = -0.205,
        },
    },
    [429] = {
        name = "BANSHEE",
        neon = { x = 0.8, y = 0.0, z = -0.46 },
        stock = {
            mass = 1400.0,
            turn_mass = 3000.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.2,
            traction_multiplier = 0.75,
            traction_loss = 0.89,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 33.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 8.0,
            brake_bias = 0.52,
            steering_lock = 34.0,
            suspension_force_level = 1.6,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 5.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.15,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.15,
            collision_damage_multiplier = 0.49,
        },
        drift = {
            suspension_lower_limit = -0.15,
            turn_mass = 5770.0,
            traction_bias = 0.478,
            centre_of_mass_y = -0.142,
            centre_of_mass_z = -0.162,
        },
    },
    [439] = {
        name = "STALLION",
        neon = { x = 0.88, y = 0.0, z = -0.62 },
        stock = {
            mass = 1600.0,
            turn_mass = 3921.3,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.15,
            traction_multiplier = 0.8,
            traction_loss = 0.75,
            traction_bias = 0.55,
            max_velocity = 160.0,
            engine_acceleration = 23.0,
            engine_inertia = 5.0,
            drive_type = "R",
            brake_deceleration = 8.17,
            brake_bias = 0.52,
            steering_lock = 35.0,
            suspension_force_level = 1.2,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.2,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.0,
            seat_offset_distance = 0.3,
            collision_damage_multiplier = 0.64,
        },
        drift = {
            suspension_lower_limit = -0.16,
            turn_mass = 4770.0,
            traction_bias = 0.478,
            centre_of_mass_y = -0.116,
            centre_of_mass_z = -0.368,
        },
    },
    [466] = {
        name = "GLENDALE",
        neon = { x = 0.95, y = 0.0, z = -0.46 },
        stock = {
            mass = 1600.0,
            turn_mass = 4000.0,
            drag_mult = 2.5,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = 0.05,
            traction_multiplier = 0.6,
            traction_loss = 0.84,
            traction_bias = 0.52,
            max_velocity = 160.0,
            engine_acceleration = 22.0,
            engine_inertia = 15.0,
            drive_type = "R",
            brake_deceleration = 6.2,
            brake_bias = 0.55,
            steering_lock = 30.0,
            suspension_force_level = 0.8,
            suspension_damping_level = 0.07,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.35,
            suspension_lower_limit = -0.22,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.5,
            seat_offset_distance = 0.23,
            collision_damage_multiplier = 0.4,
        },
        drift = {
            suspension_lower_limit = -0.16,
            turn_mass = 5480.0,
            traction_bias = 0.491,
            centre_of_mass_y = -0.157,
            centre_of_mass_z = -0.248,
        },
    },
    [475] = {
        name = "SABRE",
        neon = { x = 0.9, y = -0.1, z = -0.53 },
        stock = {
            mass = 1700.0,
            turn_mass = 4000.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.1,
            centre_of_mass_z = 0.0,
            traction_multiplier = 0.7,
            traction_loss = 0.8,
            traction_bias = 0.53,
            max_velocity = 160.0,
            engine_acceleration = 24.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 8.0,
            brake_bias = 0.52,
            steering_lock = 35.0,
            suspension_force_level = 1.3,
            suspension_damping_level = 0.08,
            suspension_high_spd_com_damp = 5.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.2,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.25,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.52,
        },
        drift = {
            suspension_lower_limit = -0.18,
            turn_mass = 5040.0,
            traction_bias = 0.463,
            centre_of_mass_y = -0.145,
            centre_of_mass_z = -0.257,
        },
    },
    [477] = {
        name = "ZR350",
        neon = { x = 1.0, y = 0.0, z = -0.5 },
        stock = {
            mass = 1400.0,
            turn_mass = 2979.7,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.2,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.8,
            traction_loss = 0.8,
            traction_bias = 0.51,
            max_velocity = 200.0,
            engine_acceleration = 28.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 11.1,
            brake_bias = 0.52,
            steering_lock = 30.0,
            suspension_force_level = 1.2,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.31,
            suspension_lower_limit = -0.15,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.24,
            collision_damage_multiplier = 0.6,
        },
        drift = {
            suspension_lower_limit = -0.13,
            turn_mass = 4890.0,
            traction_bias = 0.459,
            centre_of_mass_y = -0.108,
            centre_of_mass_z = -0.175,
        },
    },
    [494] = HOTRING,
    [502] = HOTRING,
    [503] = HOTRING,
    [496] = {
        name = "BLISTAC",
        neon = { x = 0.82, y = 0.02, z = -0.46 },
        stock = {
            mass = 1000.0,
            turn_mass = 2141.7,
            drag_mult = 2.4,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.85,
            traction_loss = 0.85,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 26.0,
            engine_inertia = 5.0,
            drive_type = "F",
            brake_deceleration = 11.0,
            brake_bias = 0.45,
            steering_lock = 30.0,
            suspension_force_level = 1.4,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.12,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.0,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.5,
        },
        drift = {
            suspension_lower_limit = -0.1,
            turn_mass = 5150.0,
            traction_bias = 0.46,
            centre_of_mass_y = -0.106,
            centre_of_mass_z = -0.183,
        },
    },
    [506] = {
        name = "SUPERGT",
        neon = { x = 0.9, y = -0.2, z = -0.5 },
        stock = {
            mass = 1400.0,
            turn_mass = 2800.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = -0.2,
            centre_of_mass_z = -0.24,
            traction_multiplier = 0.75,
            traction_loss = 0.86,
            traction_bias = 0.48,
            max_velocity = 230.0,
            engine_acceleration = 26.0,
            engine_inertia = 5.0,
            drive_type = "R",
            brake_deceleration = 8.0,
            brake_bias = 0.52,
            steering_lock = 30.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.2,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.25,
            suspension_lower_limit = -0.1,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.4,
            collision_damage_multiplier = 0.54,
        },
        drift = {
            suspension_lower_limit = -0.1,
            turn_mass = 5670.0,
            traction_bias = 0.418,
            centre_of_mass_y = -0.35,
            centre_of_mass_z = -0.212,
        },
    },
    [507] = {
        name = "ELEGANT",
        neon = { x = 1.0, y = 0.0, z = -0.58 },
        stock = {
            mass = 2200.0,
            turn_mass = 5000.0,
            drag_mult = 1.8,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.1,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.7,
            traction_loss = 0.8,
            traction_bias = 0.46,
            max_velocity = 165.0,
            engine_acceleration = 20.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 6.0,
            brake_bias = 0.55,
            steering_lock = 30.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.35,
            suspension_lower_limit = -0.15,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.2,
            collision_damage_multiplier = 0.3,
        },
        drift = {
            suspension_lower_limit = -0.1,
            turn_mass = 4750.0,
            traction_bias = 0.463,
            centre_of_mass_y = -0.167,
            centre_of_mass_z = -0.248,
        },
    },
    [526] = {
        name = "FORTUNE",
        neon = { x = 0.9, y = 0.0, z = -0.55 },
        stock = {
            mass = 1700.0,
            turn_mass = 4166.4,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.2,
            traction_multiplier = 0.7,
            traction_loss = 0.84,
            traction_bias = 0.53,
            max_velocity = 160.0,
            engine_acceleration = 20.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 8.17,
            brake_bias = 0.52,
            steering_lock = 35.0,
            suspension_force_level = 1.2,
            suspension_damping_level = 0.15,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.1,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.25,
            seat_offset_distance = 0.3,
            collision_damage_multiplier = 0.52,
        },
        drift = {
            suspension_lower_limit = -0.08,
            turn_mass = 5220.0,
            traction_bias = 0.47,
            centre_of_mass_y = -0.135,
            centre_of_mass_z = -0.263,
        },
    },
    [535] = {
        name = "SLAMVAN",
        neon = { x = 1.0, y = 0.0, z = -0.57 },
        stock = {
            mass = 1950.0,
            turn_mass = 4712.5,
            drag_mult = 4.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.1,
            centre_of_mass_z = 0.0,
            traction_multiplier = 0.65,
            traction_loss = 0.9,
            traction_bias = 0.5,
            max_velocity = 160.0,
            engine_acceleration = 40.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 10.0,
            brake_bias = 0.5,
            steering_lock = 28.0,
            suspension_force_level = 1.6,
            suspension_damping_level = 0.12,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.35,
            suspension_lower_limit = -0.14,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.36,
            collision_damage_multiplier = 0.42,
        },
        drift = {
            suspension_lower_limit = -0.14,
            turn_mass = 5080.0,
            traction_bias = 0.455,
            centre_of_mass_y = -0.161,
            centre_of_mass_z = -0.206,
        },
    },
    [540] = {
        name = "VINCENT",
        neon = { x = 1.0, y = 0.0, z = -0.64 },
        stock = {
            mass = 1800.0,
            turn_mass = 3000.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.3,
            centre_of_mass_z = 0.0,
            traction_multiplier = 0.7,
            traction_loss = 0.8,
            traction_bias = 0.5,
            max_velocity = 160.0,
            engine_acceleration = 18.0,
            engine_inertia = 20.0,
            drive_type = "F",
            brake_deceleration = 5.4,
            brake_bias = 0.6,
            steering_lock = 30.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.09,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.32,
            suspension_lower_limit = -0.16,
            suspension_bias = 0.56,
            suspension_anti_dive_multiplier = 0.0,
            seat_offset_distance = 0.26,
            collision_damage_multiplier = 0.54,
        },
        drift = {
            suspension_lower_limit = -0.12,
            turn_mass = 4890.0,
            traction_bias = 0.468,
            centre_of_mass_y = -0.217,
            centre_of_mass_z = -0.298,
        },
    },
    [542] = {
        name = "CLOVER",
        neon = { x = 0.88, y = 0.0, z = -0.55 },
        stock = {
            mass = 1600.0,
            turn_mass = 3000.0,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = 0.0,
            traction_multiplier = 0.65,
            traction_loss = 0.8,
            traction_bias = 0.52,
            max_velocity = 160.0,
            engine_acceleration = 24.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 8.0,
            brake_bias = 0.5,
            steering_lock = 35.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.1,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.25,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.52,
        },
        drift = {
            suspension_lower_limit = -0.08,
            turn_mass = 5330.0,
            traction_bias = 0.48,
            centre_of_mass_y = -0.127,
            centre_of_mass_z = -0.249,
        },
    },
    [545] = {
        name = "HUSTLER",
        neon = { x = 0.85, y = 0.0, z = -0.56 },
        stock = {
            mass = 1700.0,
            turn_mass = 4000.0,
            drag_mult = 2.5,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.05,
            traction_multiplier = 0.75,
            traction_loss = 0.75,
            traction_bias = 0.52,
            max_velocity = 160.0,
            engine_acceleration = 22.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 8.0,
            brake_bias = 0.5,
            steering_lock = 30.0,
            suspension_force_level = 0.45,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.1,
            suspension_lower_limit = -0.15,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.5,
            seat_offset_distance = 0.18,
            collision_damage_multiplier = 0.45,
        },
        drift = {
            suspension_lower_limit = -0.12,
            turn_mass = 4800.0,
            traction_bias = 0.467,
            centre_of_mass_y = -0.128,
            centre_of_mass_z = -0.353,
        },
    },
    [550] = {
        name = "SUNRISE",
        neon = { x = 1.0, y = 0.0, z = -0.58 },
        stock = {
            mass = 1600.0,
            turn_mass = 3550.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.3,
            centre_of_mass_z = 0.0,
            traction_multiplier = 0.7,
            traction_loss = 0.8,
            traction_bias = 0.52,
            max_velocity = 160.0,
            engine_acceleration = 17.0,
            engine_inertia = 5.0,
            drive_type = "F",
            brake_deceleration = 5.4,
            brake_bias = 0.6,
            steering_lock = 30.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.09,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.12,
            suspension_bias = 0.55,
            suspension_anti_dive_multiplier = 0.0,
            seat_offset_distance = 0.26,
            collision_damage_multiplier = 0.54,
        },
        drift = {
            suspension_lower_limit = -0.12,
            turn_mass = 5150.0,
            traction_bias = 0.459,
            centre_of_mass_y = -0.254,
            centre_of_mass_z = -0.293,
        },
    },
    [551] = {
        name = "MERIT",
        neon = { x = 0.95, y = 0.0, z = -0.56 },
        stock = {
            mass = 1800.0,
            turn_mass = 4500.0,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.2,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.65,
            traction_loss = 0.8,
            traction_bias = 0.49,
            max_velocity = 165.0,
            engine_acceleration = 22.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 9.0,
            brake_bias = 0.55,
            steering_lock = 30.0,
            suspension_force_level = 1.1,
            suspension_damping_level = 0.15,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.27,
            suspension_lower_limit = -0.08,
            suspension_bias = 0.54,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.2,
            collision_damage_multiplier = 0.56,
        },
        drift = {
            suspension_lower_limit = -0.06,
            turn_mass = 5130.0,
            traction_bias = 0.492,
            centre_of_mass_y = -0.133,
            centre_of_mass_z = -0.266,
        },
    },
    [558] = {
        name = "URANUS",
        neon = { x = 0.88, y = -0.1, z = -0.375 },
        stock = {
            mass = 1400.0,
            turn_mass = 2998.3,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.1,
            centre_of_mass_z = -0.3,
            traction_multiplier = 0.8,
            traction_loss = 0.85,
            traction_bias = 0.47,
            max_velocity = 200.0,
            engine_acceleration = 20.0,
            engine_inertia = 5.0,
            drive_type = "R",
            brake_deceleration = 8.0,
            brake_bias = 0.45,
            steering_lock = 30.0,
            suspension_force_level = 1.3,
            suspension_damping_level = 0.15,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.1,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.6,
        },
        drift = {
            suspension_lower_limit = -0.08,
            turn_mass = 5740.0,
            traction_bias = 0.442,
            centre_of_mass_y = -0.216,
            centre_of_mass_z = -0.108,
        },
    },
    [559] = {
        name = "JESTER",
        neon = { x = 0.9, y = 0.0, z = -0.44 },
        stock = {
            mass = 1500.0,
            turn_mass = 3600.0,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.05,
            traction_multiplier = 0.85,
            traction_loss = 0.8,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 28.0,
            engine_inertia = 10.0,
            drive_type = "F",
            brake_deceleration = 10.0,
            brake_bias = 0.45,
            steering_lock = 30.0,
            suspension_force_level = 1.1,
            suspension_damping_level = 0.1,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.15,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.6,
        },
        drift = {
            suspension_lower_limit = -0.15,
            turn_mass = 5270.0,
            traction_bias = 0.45,
            centre_of_mass_y = -0.135,
            centre_of_mass_z = -0.136,
        },
    },
    [561] = {
        name = "STRATUM",
        neon = { x = 0.9, y = 0.1, z = -0.57 },
        stock = {
            mass = 1800.0,
            turn_mass = 4500.0,
            drag_mult = 2.1,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.1,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.6,
            traction_loss = 0.85,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 20.0,
            engine_inertia = 10.0,
            drive_type = "R",
            brake_deceleration = 7.0,
            brake_bias = 0.5,
            steering_lock = 30.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.15,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.16,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.6,
        },
        drift = {
            suspension_lower_limit = -0.1,
            turn_mass = 4620.0,
            traction_bias = 0.493,
            centre_of_mass_y = 0.001,
            centre_of_mass_z = -0.265,
        },
    },
    [562] = {
        name = "ELEGY",
        neon = { x = 0.9, y = 0.1, z = -0.42 },
        stock = {
            mass = 1500.0,
            turn_mass = 3500.0,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.3,
            centre_of_mass_z = -0.15,
            traction_multiplier = 0.65,
            traction_loss = 0.9,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 28.0,
            engine_inertia = 5.0,
            drive_type = "R",
            brake_deceleration = 8.0,
            brake_bias = 0.5,
            steering_lock = 35.0,
            suspension_force_level = 1.0,
            suspension_damping_level = 0.2,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.1,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.6,
        },
        drift = {
            suspension_lower_limit = -0.08,
            turn_mass = 5000.0,
            traction_bias = 0.48,
            centre_of_mass_y = 0.0,
            centre_of_mass_z = -0.15,
        },
    },
    [565] = {
        name = "FLASH",
        neon = { x = 0.8, y = 0.0, z = -0.4 },
        stock = {
            mass = 1400.0,
            turn_mass = 2998.3,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.2,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.75,
            traction_loss = 0.9,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 24.0,
            engine_inertia = 10.0,
            drive_type = "F",
            brake_deceleration = 8.0,
            brake_bias = 0.55,
            steering_lock = 30.0,
            suspension_force_level = 1.4,
            suspension_damping_level = 0.15,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.1,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.6,
        },
        drift = {
            suspension_lower_limit = -0.1,
            turn_mass = 5720.0,
            traction_bias = 0.469,
            centre_of_mass_y = -0.127,
            centre_of_mass_z = -0.143,
        },
    },
    [587] = {
        name = "EUROS",
        neon = { x = 1.0, y = 0.0, z = -0.52 },
        stock = {
            mass = 1400.0,
            turn_mass = 2998.3,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.1,
            centre_of_mass_z = -0.1,
            traction_multiplier = 0.7,
            traction_loss = 0.8,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 24.0,
            engine_inertia = 5.0,
            drive_type = "4",
            brake_deceleration = 8.0,
            brake_bias = 0.55,
            steering_lock = 30.0,
            suspension_force_level = 1.2,
            suspension_damping_level = 0.15,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.1,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.3,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.6,
        },
        drift = {
            suspension_lower_limit = -0.08,
            turn_mass = 5200.0,
            traction_bias = 0.436,
            centre_of_mass_y = -0.208,
            centre_of_mass_z = -0.171,
        },
    },
    [602] = {
        name = "ALPHA",
        neon = { x = 1.0, y = 0.0, z = -0.55 },
        stock = {
            mass = 1500.0,
            turn_mass = 3400.0,
            drag_mult = 2.0,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.1,
            centre_of_mass_z = -0.2,
            traction_multiplier = 0.7,
            traction_loss = 0.8,
            traction_bias = 0.5,
            max_velocity = 200.0,
            engine_acceleration = 23.0,
            engine_inertia = 5.0,
            drive_type = "R",
            brake_deceleration = 7.0,
            brake_bias = 0.55,
            steering_lock = 30.0,
            suspension_force_level = 1.2,
            suspension_damping_level = 0.12,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.3,
            suspension_lower_limit = -0.15,
            suspension_bias = 0.5,
            suspension_anti_dive_multiplier = 0.4,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.5,
        },
        drift = {
            suspension_lower_limit = -0.13,
            turn_mass = 4890.0,
            traction_bias = 0.461,
            centre_of_mass_y = -0.134,
            centre_of_mass_z = -0.269,
        },
    },
    [603] = {
        name = "PHOENIX",
        neon = { x = 0.95, y = 0.0, z = -0.6 },
        stock = {
            mass = 1500.0,
            turn_mass = 4000.0,
            drag_mult = 2.2,
            centre_of_mass_x = 0.0,
            centre_of_mass_y = 0.3,
            centre_of_mass_z = -0.15,
            traction_multiplier = 0.7,
            traction_loss = 0.9,
            traction_bias = 0.52,
            max_velocity = 200.0,
            engine_acceleration = 26.0,
            engine_inertia = 5.0,
            drive_type = "R",
            brake_deceleration = 6.0,
            brake_bias = 0.55,
            steering_lock = 30.0,
            suspension_force_level = 0.8,
            suspension_damping_level = 0.08,
            suspension_high_spd_com_damp = 0.0,
            suspension_upper_limit = 0.28,
            suspension_lower_limit = -0.24,
            suspension_bias = 0.59,
            suspension_anti_dive_multiplier = 0.4,
            seat_offset_distance = 0.25,
            collision_damage_multiplier = 0.5,
        },
        drift = {
            suspension_lower_limit = -0.18,
            turn_mass = 4470.0,
            traction_bias = 0.446,
            centre_of_mass_y = -0.132,
            centre_of_mass_z = -0.272,
        },
    },
}

for _, car in pairs(CARS) do
    car.stock_profile = car.stock
    car.drift_profile = mergeTables(car.stock, DRIFT.DEFAULTS, car.drift)
end

-- ============================================================================
-- Работа с handling
-- ============================================================================

local MODEL_INFO = {
    ARRAY = 0xA9B0C8,
    HANDLING_ID = 0x4A,
}

local HANDLING = {
    BASE = 0xC2B9DC,
    STRIDE = 0xE0,
    MANAGER = 0xC2B9C8,
    CONVERT_DATA_TO_GAME_UNITS = 0x6F5080,
    SETUP_SUSPENSION_LINES = 0x6A65D0,
    OFF = {
        DRAG_MULT = 0x10,
        GEARS = 0x2C,
        DRIVE_TYPE = 0x74,
        NUM_GEARS = 0x76,
        FLAGS = 0x78,
        ENGINE_ACCEL = 0x7C,
        MAX_VELOCITY = 0x84,
        TRANSMISSION_END = 0x90,
        MASS_RECPR = 0x08,
        PERCENT_SUBMERGED = 0x20,
        BUOYANCY_CONSTANT = 0x24,
        COLLISION_DAMAGE = 0xC8,
    },
    VEH = {
        CURRENT_GEAR = 0x4B4,
        GEAR_CHANGE_COUNT = 0x4B8,
    },
    PHYS = {
        MASS = 0x8C,
        TURN_MASS = 0x90,
        AIR_RESISTANCE = 0x98,
        BUOYANCY = 0xA0,
        CENTRE_OF_MASS = 0xA4,
    },
    scratch = nil,
    stock = {},
}

HANDLING.FIELDS = {
    { "mass", 0x04 },
    { "turn_mass", 0x0C },
    { "drag_mult", HANDLING.OFF.DRAG_MULT },
    { "centre_of_mass_x", 0x14 },
    { "centre_of_mass_y", 0x18 },
    { "centre_of_mass_z", 0x1C },
    { "traction_multiplier", 0x28 },
    { "traction_loss", 0xA4 },
    { "traction_bias", 0xA8 },
    { "engine_acceleration", HANDLING.OFF.ENGINE_ACCEL, 12500 },
    { "engine_inertia", 0x80 },
    { "brake_deceleration", 0x94, 2500 },
    { "brake_bias", 0x98 },
    { "steering_lock", 0xA0 },
    { "suspension_force_level", 0xAC },
    { "suspension_damping_level", 0xB0 },
    { "suspension_high_spd_com_damp", 0xB4 },
    { "suspension_upper_limit", 0xB8 },
    { "suspension_lower_limit", 0xBC },
    { "suspension_bias", 0xC0 },
    { "suspension_anti_dive_multiplier", 0xC4 },
    { "seat_offset_distance", 0xD4 },
}

function saveStockHandling(base)
    local saved = HANDLING.stock[base]
    if saved then return saved end

    saved = {}
    for i = 0, HANDLING.STRIDE / 4 - 1 do
        saved[i] = mem.getuint32(base + i * 4, false)
    end

    HANDLING.stock[base] = saved
    return saved
end

function restoreStockHandling(base, saved)
    for i = 0, HANDLING.STRIDE / 4 - 1 do
        mem.setuint32(base + i * 4, saved[i], false)
    end
end

function writeHandling(base, profile)
    local OFF = HANDLING.OFF

    for _, field in ipairs(HANDLING.FIELDS) do
        local name, offset, scale = field[1], field[2], field[3]
        local value = profile[name]

        if scale then value = value / scale end

        mem.setfloat(base + offset, value, false)
    end

    mem.setuint8(base + OFF.DRIVE_TYPE, string.byte(profile.drive_type), false)

    local mass = profile.mass
    local percentSubmerged = mem.getuint8(base + OFF.PERCENT_SUBMERGED, false)
    local buoyancy = mem.getfloat(base + OFF.BUOYANCY_CONSTANT, false)
    if percentSubmerged > 0 then
        buoyancy = mass * 0.8 / percentSubmerged
    end

    mem.setfloat(base + OFF.COLLISION_DAMAGE, profile.collision_damage_multiplier * 2000 / mass, false)
    mem.setfloat(base + OFF.MASS_RECPR, 1 / mass, false)
    mem.setfloat(base + OFF.BUOYANCY_CONSTANT, buoyancy, false)
end

function clampCurrentGear(car, maxGear)
    if not car or not doesVehicleExist(car) then return end

    local carPtr = getCarPointer(car)
    if carPtr == 0 then return end

    local gear = mem.getuint8(carPtr + HANDLING.VEH.CURRENT_GEAR, false)
    if gear > maxGear then
        mem.setuint8(carPtr + HANDLING.VEH.CURRENT_GEAR, maxGear, false)
        mem.setfloat(carPtr + HANDLING.VEH.GEAR_CHANGE_COUNT, 0.0, false)
    end
end

function getHandlingNumGears(base)
    if not base or base == 0 then return DRIFT.GEARS end
    return mem.getuint8(base + HANDLING.OFF.NUM_GEARS, false)
end

function updateCarPhysics(car, profile, base)
    local carPtr = getCarPointer(car)
    if carPtr == 0 then return end

    local PHYS = HANDLING.PHYS

    local drag = profile.drag_mult
    local airResistance = drag
    if drag > 0.01 then airResistance = drag / 1000 / 2 end

    mem.setfloat(carPtr + PHYS.MASS, profile.mass, false)
    mem.setfloat(carPtr + PHYS.TURN_MASS, profile.turn_mass, false)
    mem.setfloat(carPtr + PHYS.AIR_RESISTANCE, airResistance, false)
    mem.setfloat(carPtr + PHYS.BUOYANCY, mem.getfloat(base + HANDLING.OFF.BUOYANCY_CONSTANT, false), false)
    mem.setfloat(carPtr + PHYS.CENTRE_OF_MASS, profile.centre_of_mass_x, false)
    mem.setfloat(carPtr + PHYS.CENTRE_OF_MASS + 4, profile.centre_of_mass_y, false)
    mem.setfloat(carPtr + PHYS.CENTRE_OF_MASS + 8, profile.centre_of_mass_z, false)

    callMethod(HANDLING.SETUP_SUSPENSION_LINES, carPtr, 0, 0)
end

function applyDriftTransmission(base, profile)
    local OFF = HANDLING.OFF

    if not HANDLING.scratch then
        HANDLING.scratch = allocateMemory(HANDLING.STRIDE)
    end

    local scratch = HANDLING.scratch
    mem.copy(scratch, base, HANDLING.STRIDE, false)

    mem.setfloat(scratch + OFF.DRAG_MULT, profile.drag_mult, false)
    mem.setfloat(scratch + OFF.ENGINE_ACCEL, profile.engine_acceleration * 0.4, false)
    mem.setfloat(scratch + OFF.MAX_VELOCITY, profile.max_velocity, false)
    mem.setuint8(scratch + OFF.NUM_GEARS, DRIFT.GEARS, false)

    local flags = mem.getuint32(scratch + OFF.FLAGS, false)
    flags = bit.band(flags, bit.bnot(3))
    flags = bit.bor(flags, 1)
    mem.setuint32(scratch + OFF.FLAGS, toUint32(flags), false)

    callMethod(HANDLING.CONVERT_DATA_TO_GAME_UNITS, HANDLING.MANAGER, 1, 0, scratch)

    if mem.getfloat(scratch + OFF.MAX_VELOCITY, false) <= 0 then return false end

    mem.copy(base + OFF.GEARS, scratch + OFF.GEARS, OFF.ENGINE_ACCEL - OFF.GEARS, false)
    mem.copy(base + OFF.MAX_VELOCITY, scratch + OFF.MAX_VELOCITY, OFF.TRANSMISSION_END - OFF.MAX_VELOCITY, false)

    return true
end

-- ============================================================================
-- Данные об авто из памяти
-- ============================================================================

local VEHICLE_COLORS = {
    TABLE = 0xB4E480,
    EXT = {
        0x177517FF, 0x210606FF, 0x125478FF, 0x452A0DFF, 0x571E1EFF, 0x010701FF, 0x25225AFF, 0x2C89AAFF, 0x8A4DBDFF, 0x35963AFF,
        0xB7B7B7FF, 0x464C8DFF, 0x84888CFF, 0x817867FF, 0x817A26FF, 0x6A506FFF, 0x583E6FFF, 0x8CB972FF, 0x824F78FF, 0x6D276AFF,
        0x1E1D13FF, 0x1E1306FF, 0x1F2518FF, 0x2C4531FF, 0x1E4C99FF, 0x2E5F43FF, 0x1E9948FF, 0x1E9999FF, 0x999976FF, 0x7C8499FF,
        0x992E1EFF, 0x2C1E08FF, 0x142407FF, 0x993E4DFF, 0x1E4C99FF, 0x198181FF, 0x1A292AFF, 0x16616FFF, 0x1B6687FF, 0x6C3F99FF,
        0x481A0EFF, 0x7A7399FF, 0x746D99FF, 0x53387EFF, 0x222407FF, 0x3E190CFF, 0x46210EFF, 0x991E1EFF, 0x8D4C8DFF, 0x805B80FF,
        0x7B3E7EFF, 0x3C1737FF, 0x733517FF, 0x781818FF, 0x83341AFF, 0x8E2F1CFF, 0x7E3E53FF, 0x7C6D7CFF, 0x020C02FF, 0x072407FF,
        0x163012FF, 0x16301BFF, 0x642B4FFF, 0x368452FF, 0x999590FF, 0x818D96FF, 0x99991EFF, 0x7F994CFF, 0x839292FF, 0x788222FF,
        0x2B3C99FF, 0x3A3A0BFF, 0x8A794EFF, 0x0E1F49FF, 0x15371CFF, 0x15273AFF, 0x375775FF, 0x060820FF, 0x071326FF, 0x20394BFF,
        0x2C5089FF, 0x15426CFF, 0x103250FF, 0x241663FF, 0x692015FF, 0x8C8D94FF, 0x516013FF, 0x090F02FF, 0x8C573AFF, 0x52888EFF,
        0x995C52FF, 0x99581EFF, 0x993A63FF, 0x998F4EFF, 0x99311EFF, 0x0D1842FF, 0x521E1EFF, 0x42420DFF, 0x4C991EFF, 0x082A1DFF,
        0x96821DFF, 0x197F19FF, 0x3B141FFF, 0x745217FF, 0x893F8DFF, 0x7E1A6CFF, 0x0B370BFF, 0x27450DFF, 0x071F24FF, 0x784573FF,
        0x8A653AFF, 0x732617FF, 0x319490FF, 0x56941DFF, 0x59163DFF, 0x1B8A2FFF, 0x38160BFF, 0x041804FF, 0x355D8EFF, 0x2E3F5BFF,
        0x561A28FF, 0x4E0E27FF, 0x706C67FF, 0x3B3E42FF, 0x2E2D33FF, 0x7B7E7DFF, 0x4A4442FF, 0x28344EFF,
    },
}

function getVehicleHandlingId(model)
    local modelInfo = mem.getint32(MODEL_INFO.ARRAY + model * 4, false)
    return mem.getint16(modelInfo + MODEL_INFO.HANDLING_ID, false)
end

function getVehicleColorRGB(index)
    if index < 0 or index > 255 then return nil end

    if index >= 128 then
        local value = VEHICLE_COLORS.EXT[index - 127]
        local r = math.floor(value / 0x1000000)
        local g = math.floor(value / 0x10000) % 0x100
        local b = math.floor(value / 0x100) % 0x100

        return imgui.ImVec4(r / 255, g / 255, b / 255, 1.0)
    end

    local addr = VEHICLE_COLORS.TABLE + index * 4
    local r = mem.getuint8(addr, false)
    local g = mem.getuint8(addr + 1, false)
    local b = mem.getuint8(addr + 2, false)

    return imgui.ImVec4(r / 255, g / 255, b / 255, 1.0)
end

-- ============================================================================
-- Подруливание (CounterSteer)
-- ============================================================================

local STEER = {
    ANGLE_OFFSET = 0x494,
    MOVE_SPEED_OFFSET = 0x44,
    PATCH = {
        ADDR = 0x6ADD22,
        ORIGINAL = {0x89, 0x8E, 0x94, 0x04, 0x00, 0x00},
        BYTES = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90},
    },
    MULT = 0.852,
    TURN_RATE = math.rad(2.3),
    MAX_TURN = 0.7,
    TURN_DECAY = 0.12,
    MAX_WHEEL_ANGLE = 1.8,
    MAX_SLIP_ANGLE = 1.8,
    MIN_SPEED = 0.05,
    SEND_KEYS_PER_RAD = 256,
    RECV_KEYS_PER_RAD = 166,
    TICK = 1 / 40,
    MAX_TICKS = 5,
    TIME_STEP_ADDR = 0xB7CB5C,
    enabled = false,
    turn = 0,
    wheel = 0,
    accumulator = 0,
}

patchTurning = makeCodePatch(STEER.PATCH.ADDR, STEER.PATCH.BYTES, STEER.PATCH.ORIGINAL)

function wrapPi(angle)
    return (angle + math.pi) % (2 * math.pi) - math.pi
end

function getWheelAngleAddress(car)
    return getCarPointer(car) + STEER.ANGLE_OFFSET
end

function getCarVelocity(car)
    local pointer = getCarPointer(car)
    local x = mem.getfloat(pointer + STEER.MOVE_SPEED_OFFSET, true)
    local y = mem.getfloat(pointer + STEER.MOVE_SPEED_OFFSET + 4, true)
    local z = mem.getfloat(pointer + STEER.MOVE_SPEED_OFFSET + 8, true)
    return x, y, z
end

function getCarYaw(car)
    local qx, qy, qz, qw = getVehicleQuaternion(car)
    return -math.atan2(qx * qy + qz * qw, 0.5 - qx * qx - qz * qz)
end

function setCounterSteerEnabled(state)
    if STEER.enabled == state then return end
    STEER.enabled = state
    STEER.turn = 0
    STEER.wheel = 0
    STEER.accumulator = STEER.TICK
    patchTurning(state)
end

function ev.onVehicleSync(_, vehicleId, bs)
    if not STEER.enabled then return end
    local found, car = sampGetCarHandleBySampVehicleId(vehicleId)
    if not found then return end

    local value = bs.leftRightKeys
    if value > 128 then
        value = value - 65536
    end
    mem.setfloat(getWheelAngleAddress(car), -value / STEER.RECV_KEYS_PER_RAD, true)
end

function ev.onSendVehicleSync(bs)
    if not STEER.enabled then return end

    local angle = mem.getfloat(getWheelAngleAddress(currentCar.handle), true)
    bs.leftRightKeys = clamp(round(-angle * STEER.SEND_KEYS_PER_RAD), -128, 128)
end

function updateManualTurn()
    local held = false
    if not isInputBlocked() then
        if isKeyDown(keys.VK_A) or isKeyDown(keys.VK_LEFT) then
            STEER.turn = math.min(STEER.turn + STEER.TURN_RATE, STEER.MAX_TURN)
            held = true
        end
        if isKeyDown(keys.VK_D) or isKeyDown(keys.VK_RIGHT) then
            STEER.turn = math.max(STEER.turn - STEER.TURN_RATE, -STEER.MAX_TURN)
            held = true
        end
    end
    if not held then
        STEER.turn = STEER.turn * (1 - STEER.TURN_DECAY)
    end
end

function getWheelAngle(car)
    local wheel = STEER.turn
    local vx, vy = getCarVelocity(car)
    if math.sqrt(vx * vx + vy * vy) > STEER.MIN_SPEED then
        local slip = wrapPi(getCarYaw(car) - math.atan2(vx, vy))
        if math.abs(slip) < STEER.MAX_SLIP_ANGLE then
            wheel = clamp(slip * STEER.MULT + STEER.turn, -STEER.MAX_WHEEL_ANGLE, STEER.MAX_WHEEL_ANGLE)
        end
    end
    return wheel
end

function updateSteering()
    local car = currentCar.handle

    local frameTime = mem.getfloat(STEER.TIME_STEP_ADDR, false) / 50
    STEER.accumulator = math.min(STEER.accumulator + frameTime, STEER.TICK * STEER.MAX_TICKS)

    local ticked = false
    while STEER.accumulator >= STEER.TICK - 0.0001 do
        STEER.accumulator = STEER.accumulator - STEER.TICK
        updateManualTurn()
        ticked = true
    end

    if ticked then
        STEER.wheel = getWheelAngle(car)
    end

    mem.setfloat(getWheelAngleAddress(car), STEER.wheel, true)
end

setExtraAirResistanceDisabled = makeCodePatch(DRIFT.AIR_RESISTANCE.ADDR, DRIFT.AIR_RESISTANCE.PATCH)
setNitroDisabled = makeCodePatch(DRIFT.NITRO_CONTROL.ADDR, DRIFT.NITRO_CONTROL.PATCH)

function stopActiveNitro(car)
    local ptr = getCarPointer(car)

    mem.setfloat(ptr + 0x8A4, 1.0, false)
    callMethod(0x6A3E60, ptr, 0, 0)
end

function setHydraulicsDisabled(car, disabled)
    local ptr = getCarPointer(car)
    if ptr == 0 then return end

    local H = DRIFT.HYDRAULICS
    local addr = ptr + H.OFFSET
    local flags = mem.getuint32(addr, false)

    if disabled then
        if bit.band(flags, H.INSTALLED) ~= 0 then
            currentCar.hydraulics_removed = true
            mem.setuint32(addr, toUint32(bit.band(flags, bit.bnot(H.INSTALLED))), false)
        end
    elseif currentCar.hydraulics_removed then
        currentCar.hydraulics_removed = nil
        mem.setuint32(addr, toUint32(bit.bor(flags, H.INSTALLED)), false)
    end
end

function applyHandling(driftEnabled)
    local car = currentCar.handle
    if not car or not currentCar.is_driver or not currentCar.stock_profile then return false end

    local base = currentCar.handling_base
    local saved = saveStockHandling(base)
    local profile = driftEnabled and currentCar.drift_profile or currentCar.stock_profile

    if driftEnabled then
        writeHandling(base, profile)
        if not applyDriftTransmission(base, profile) then
            restoreStockHandling(base, saved)
            return false
        end
    else
        restoreStockHandling(base, saved)
    end

    updateCarPhysics(car, profile, base)
    clampCurrentGear(car, getHandlingNumGears(base))

    setCounterSteerEnabled(driftEnabled)
    setExtraAirResistanceDisabled(driftEnabled)
    setNitroDisabled(driftEnabled)
    setHydraulicsDisabled(car, driftEnabled)

    return true
end

function disableDriftMode()
    if not DRIFT.enabled then return end

    local base = currentCar.handling_base

    setHydraulicsDisabled(currentCar.handle, false)
    restoreStockHandling(base, HANDLING.stock[base])
    updateCarPhysics(currentCar.handle, currentCar.stock_profile, base)
    clampCurrentGear(currentCar.handle, getHandlingNumGears(base))

    DRIFT.enabled = false
    setCounterSteerEnabled(false)
    setExtraAirResistanceDisabled(false)
    setNitroDisabled(false)
end

function toggleDriftMode()
    if isInputBlocked() then return end

    local enabled = not DRIFT.enabled
    if not applyHandling(enabled) then return end

    DRIFT.enabled = enabled
    if enabled then
        stopActiveNitro(currentCar.handle)
    end
end

-- ============================================================================
-- Визуальные повреждения авто
-- ============================================================================

local VISUAL_DAMAGE = {
    disabled = false,
    PATCHES = {
        { ADDR = 0x6B1350, ORIGINAL = {0x53, 0x55, 0x56, 0x57, 0x8B, 0x7C}, BYTES = {0xC2, 0x08, 0x00} },
        { ADDR = 0x6B1480, ORIGINAL = {0x53, 0x55, 0x56, 0x57, 0x8B, 0x7C}, BYTES = {0xC2, 0x08, 0x00} },
        { ADDR = 0x6B1600, ORIGINAL = {0x6A, 0xFF, 0x68, 0x78, 0x81, 0x84}, BYTES = {0xC2, 0x08, 0x00} },
    },
    patchers = {},
}

for i, patch in ipairs(VISUAL_DAMAGE.PATCHES) do
    VISUAL_DAMAGE.patchers[i] = makeCodePatch(patch.ADDR, patch.BYTES, patch.ORIGINAL)
end

function setVisualDamageDisabled(state)
    if VISUAL_DAMAGE.disabled == state then return end
    VISUAL_DAMAGE.disabled = state
    for i = 1, #VISUAL_DAMAGE.patchers do
        VISUAL_DAMAGE.patchers[i](state)
    end
end

function toggleVisualDamage()
    local disabled = not cfg.tuning.visual_damage_disabled
    cfg.tuning.visual_damage_disabled = disabled
    saveConfig(cfg)
    setVisualDamageDisabled(disabled)
end

-- ============================================================================
-- Развал колёс (Camber)
-- ============================================================================

ffi.cdef[[
    void* __stdcall VirtualAlloc(void* addr, size_t size, unsigned long allocType, unsigned long protect);
    int   __stdcall VirtualFree(void* addr, size_t size, unsigned long freeType);
]]

local CAMBER = {
    GATE = 0x6AA6EE,
    FRONT_CONT = 0x6AA6F4,
    SOLID_PATH = 0x6AAA8F,
    SOLID_GATE = 0x6AAAC2,
    SOLID_CONT = 0x6AAAC7,
    FMUL_PTR = 0x6AA954,
    STOCK_PTR = 0x858B8C,
    WHEEL_SIZE = 0x6A06F0,
    ASIN = 0x821E70,
    GATE_BYTES = { 0x0F, 0x85, 0x9B, 0x03, 0x00, 0x00 },
    SOLID_BYTES = { 0x8B, 0x44, 0x24, 0x14, 0x50 },
    STOCK_VALUE = 0.5,
    MAX_DEG = 30,
    FLIP_FRONT = { [409] = true, [471] = true, [542] = true, [555] = true, [599] = true },
    MODEL_FIRST = 400,
    MODEL_COUNT = 212,
    DATA = {
        REAR = 0,
        REAR_ON = 4,
        CURRENT = 8,
        ACTIVE = 12,
        FRONT_DEFAULT = 16,
        FRONT_TABLE = 32,
        CODE = nil,
    },
    CC = { JNE = 0x85, JE = 0x84, JAE = 0x83 },
    block = nil,
    base = nil,
    cursor = 0,
    labels = {},
    fixups = {},
    uid = 0,
}
CAMBER.DATA.CODE = CAMBER.DATA.FRONT_TABLE + CAMBER.MODEL_COUNT * 4 + 16

function camberDegToValue(deg)
    return CAMBER.STOCK_VALUE - deg / 60
end

function camberEmit8(value)
    mem.setuint8(CAMBER.cursor, value, true)
    CAMBER.cursor = CAMBER.cursor + 1
end

function camberEmit32(value)
    mem.setuint32(CAMBER.cursor, value, true)
    CAMBER.cursor = CAMBER.cursor + 4
end

function camberEmitInt32(value)
    mem.setint32(CAMBER.cursor, value, true)
    CAMBER.cursor = CAMBER.cursor + 4
end

function camberSetLabel(name)
    CAMBER.labels[name] = CAMBER.cursor
end

function camberEmitRel(target)
    if type(target) == "string" then
        CAMBER.fixups[#CAMBER.fixups + 1] = { pos = CAMBER.cursor, name = target }
        camberEmit32(0)
    else
        camberEmitInt32(target - (CAMBER.cursor + 4))
    end
end

function camberEmitJump(target)
    camberEmit8(0xE9)
    camberEmitRel(target)
end

function camberEmitJcc(cc, target)
    camberEmit8(0x0F)
    camberEmit8(cc)
    camberEmitRel(target)
end

function camberEmitLoadFront()
    CAMBER.uid = CAMBER.uid + 1
    local default, done = "def" .. CAMBER.uid, "done" .. CAMBER.uid
    local D = CAMBER.DATA

    camberEmit8(0x0F); camberEmit8(0xB7); camberEmit8(0x46); camberEmit8(0x22)
    camberEmit8(0x2D); camberEmit32(CAMBER.MODEL_FIRST)
    camberEmit8(0x3D); camberEmit32(CAMBER.MODEL_COUNT)
    camberEmitJcc(CAMBER.CC.JAE, default)
    camberEmit8(0x8B); camberEmit8(0x04); camberEmit8(0x85)
    camberEmit32(CAMBER.base + D.FRONT_TABLE)
    camberEmitJump(done)
    camberSetLabel(default)
    camberEmit8(0xA1); camberEmit32(CAMBER.base + D.FRONT_DEFAULT)
    camberSetLabel(done)
end

function installCamber()
    if CAMBER.base then return true end

    for i = 1, #CAMBER.GATE_BYTES do
        if mem.getuint8(CAMBER.GATE + i - 1, true) ~= CAMBER.GATE_BYTES[i] then return false end
    end

    for i = 1, #CAMBER.SOLID_BYTES do
        if mem.getuint8(CAMBER.SOLID_GATE + i - 1, true) ~= CAMBER.SOLID_BYTES[i] then return false end
    end

    if mem.getuint8(CAMBER.FMUL_PTR - 2, true) ~= 0xD8
        or mem.getuint8(CAMBER.FMUL_PTR - 1, true) ~= 0x0D
        or mem.getuint32(CAMBER.FMUL_PTR, true) ~= CAMBER.STOCK_PTR then
        return false
    end

    CAMBER.block = ffi.C.VirtualAlloc(nil, 4096, 0x3000, 0x40)
    if CAMBER.block == nil then return false end

    local base = tonumber(ffi.cast("uintptr_t", CAMBER.block))
    CAMBER.base = base

    local D, CC = CAMBER.DATA, CAMBER.CC
    local STOCK_PTR = CAMBER.STOCK_PTR

    local stock = mem.getfloat(STOCK_PTR, true)
    mem.setfloat(base + D.REAR, stock, true)
    mem.setuint32(base + D.REAR_ON, 0, true)
    mem.setfloat(base + D.CURRENT, stock, true)
    mem.setfloat(base + D.ACTIVE, stock, true)
    mem.setfloat(base + D.FRONT_DEFAULT, stock, true)
    for i = 0, CAMBER.MODEL_COUNT - 1 do
        mem.setfloat(base + D.FRONT_TABLE + i * 4, stock, true)
    end

    local entry = base + D.CODE
    CAMBER.cursor = entry
    CAMBER.labels = {}
    CAMBER.fixups = {}
    CAMBER.uid = 0

    camberEmitJcc(CC.JNE, "solid_pre")
    camberEmit8(0x84); camberEmit8(0xDB)
    camberEmitJcc(CC.JNE, "rear")
    camberEmit8(0x50)
    camberEmitLoadFront()
    camberEmit8(0xA3); camberEmit32(base + D.CURRENT)
    camberEmit8(0xA3); camberEmit32(base + D.ACTIVE)
    camberEmit8(0x58)
    camberEmitJump(CAMBER.FRONT_CONT)

    camberSetLabel("rear")
    camberEmit8(0x83); camberEmit8(0x3D); camberEmit32(base + D.REAR_ON); camberEmit8(0)
    camberEmitJcc(CC.JE, "solid_pre")
    camberEmit8(0x50)
    camberEmit8(0xA1); camberEmit32(base + D.REAR)
    camberEmit8(0xA3); camberEmit32(base + D.CURRENT)
    camberEmit8(0xA3); camberEmit32(base + D.ACTIVE)
    camberEmit8(0x58)
    camberEmitJump(CAMBER.FRONT_CONT)

    camberSetLabel("solid_pre")
    camberEmit8(0x50)
    camberEmit8(0x84); camberEmit8(0xDB)
    camberEmitJcc(CC.JNE, "sp_rear")
    camberEmitLoadFront()
    camberEmitJump("sp_store")
    camberSetLabel("sp_rear")
    camberEmit8(0xA1); camberEmit32(base + D.REAR)
    camberSetLabel("sp_store")
    camberEmit8(0xA3); camberEmit32(base + D.ACTIVE)
    camberEmit8(0x58)
    camberEmitJump(CAMBER.SOLID_PATH)

    local solidEntry = CAMBER.cursor
    camberEmit8(0xA1); camberEmit32(base + D.ACTIVE)
    camberEmit8(0x3B); camberEmit8(0x05); camberEmit32(STOCK_PTR)
    camberEmitJcc(CC.JE, "solid_orig")
    camberEmit8(0x8B); camberEmit8(0x4C); camberEmit8(0x24); camberEmit8(0x20)
    camberEmit8(0x31); camberEmit8(0xC0)
    camberEmit8(0x84); camberEmit8(0xDB)
    camberEmit8(0x0F); camberEmit8(0x94); camberEmit8(0xC0)
    camberEmit8(0x50)
    camberEmit8(0xE8); camberEmitRel(CAMBER.WHEEL_SIZE)
    camberEmit8(0xD9); camberEmit8(0x05); camberEmit32(STOCK_PTR)
    camberEmit8(0xD8); camberEmit8(0x25); camberEmit32(base + D.ACTIVE)
    camberEmit8(0xDE); camberEmit8(0xC9)
    camberEmit8(0xD9); camberEmit8(0x44); camberEmit8(0x24); camberEmit8(0x18)
    camberEmit8(0xDE); camberEmit8(0xC9)
    camberEmit8(0xD9); camberEmit8(0xE0)
    camberEmit8(0xE8); camberEmitRel(CAMBER.ASIN)
    camberEmit8(0xD8); camberEmit8(0x44); camberEmit8(0x24); camberEmit8(0x14)
    camberEmit8(0xD9); camberEmit8(0x5C); camberEmit8(0x24); camberEmit8(0x14)
    camberSetLabel("solid_orig")
    camberEmit8(0x8B); camberEmit8(0x44); camberEmit8(0x24); camberEmit8(0x14)
    camberEmit8(0x50)
    camberEmitJump(CAMBER.SOLID_CONT)

    for _, fixup in ipairs(CAMBER.fixups) do
        mem.setint32(fixup.pos, CAMBER.labels[fixup.name] - (fixup.pos + 4), true)
    end

    mem.setuint8(CAMBER.GATE, 0xE9, true)
    mem.setint32(CAMBER.GATE + 1, entry - (CAMBER.GATE + 5), true)
    mem.setuint8(CAMBER.GATE + 5, 0x90, true)
    mem.setuint8(CAMBER.SOLID_GATE, 0xE9, true)
    mem.setint32(CAMBER.SOLID_GATE + 1, solidEntry - (CAMBER.SOLID_GATE + 5), true)
    mem.setuint32(CAMBER.FMUL_PTR, base + D.CURRENT, true)

    return true
end

function uninstallCamber()
    if not CAMBER.base then return end

    mem.setuint32(CAMBER.FMUL_PTR, CAMBER.STOCK_PTR, true)
    for i = 1, #CAMBER.GATE_BYTES do
        mem.setuint8(CAMBER.GATE + i - 1, CAMBER.GATE_BYTES[i], true)
    end
    for i = 1, #CAMBER.SOLID_BYTES do
        mem.setuint8(CAMBER.SOLID_GATE + i - 1, CAMBER.SOLID_BYTES[i], true)
    end

    ffi.C.VirtualFree(CAMBER.block, 0, 0x8000)
    CAMBER.block = nil
    CAMBER.base = nil
end

function applyFrontCamber(deg)
    local D = CAMBER.DATA
    local normal = camberDegToValue(deg)
    local flipped = CAMBER.STOCK_VALUE + deg / 60

    mem.setfloat(CAMBER.base + D.FRONT_DEFAULT, normal, true)
    for i = 0, CAMBER.MODEL_COUNT - 1 do
        local value = CAMBER.FLIP_FRONT[CAMBER.MODEL_FIRST + i] and flipped or normal
        mem.setfloat(CAMBER.base + D.FRONT_TABLE + i * 4, value, true)
    end
end

function applyRearCamber(deg)
    local D = CAMBER.DATA
    mem.setfloat(CAMBER.base + D.REAR, camberDegToValue(deg), true)
    mem.setuint32(CAMBER.base + D.REAR_ON, deg > 0 and 1 or 0, true)
end

function applyCamber()
    if not CAMBER.base then return end

    applyFrontCamber(clamp(cfg.tuning.camber.front, 0, CAMBER.MAX_DEG))
    applyRearCamber(clamp(cfg.tuning.camber.back, 0, CAMBER.MAX_DEG))
end

-- ============================================================================
-- Ширина колёс
-- ============================================================================

local WHEEL_WIDTH = {
    FLAGS_OFFSET = 0x38C,
    FRONT_MASK = 0x0F00,
    REAR_MASK = 0xF000,
    FRONT_WIDE = 0x0400,
    REAR_WIDE = 0x4000,
}

function applyWheelWidth()
    local car = currentCar.handle
    if not car or not currentCar.is_automobile then return end

    local ptr = getCarPointer(car)
    if ptr == 0 then return end

    local W = WHEEL_WIDTH
    local width = cfg.tuning.width
    local stock = mem.getuint32(currentCar.handling_base + HANDLING.OFF.FLAGS, false)
    local front = width.front == true and W.FRONT_WIDE or bit.band(stock, W.FRONT_MASK)
    local rear = width.back == true and W.REAR_WIDE or bit.band(stock, W.REAR_MASK)

    local addr = ptr + W.FLAGS_OFFSET
    local keep = bit.band(mem.getuint32(addr, false), bit.bnot(W.FRONT_MASK + W.REAR_MASK))
    mem.setuint32(addr, toUint32(bit.bor(keep, front, rear)), false)
end

-- ============================================================================
-- Круиз-контроль
-- ============================================================================

local CRUISE = {
    PAD_POINTER = 0xB73458,
    BUTTON_SQUARE_OFFSET = 0x1C,
    BUTTON_CROSS_OFFSET = 0x20,
    BUTTON_SQUARE = 14,
    BUTTON_CROSS = 16,
    MIN_SPEED = 1.0,
    TARGET_SPEED_BONUS = 0.25,
    STUCK_CHECK_DISTANCE = 1.0,
    STUCK_CHECK_TIME = 500,
    SPEED_TO_ANGLE = 10.0,
    MAX_ANGLE = 90.0,
    MAX_BUTTON_VALUE = 255.0,
}

function stopCruise()
    currentCar.cruise_pending = false
    if not currentCar.cruise_active then return end

    currentCar.cruise_active = false
    removeStuckCarCheck(currentCar.handle)
end

function handleCruiseKey()
    if isInputBlocked() or not isKeyJustPressed(cfg.keys.cruise_toggle.value) then return end

    if currentCar.cruise_active then
        stopCruise()
    else
        currentCar.cruise_pending = true
    end
end

function startCruiseIfPending()
    if not currentCar.cruise_pending then return end
    if isButtonPressed(PLAYER_HANDLE, CRUISE.BUTTON_CROSS) then return end

    currentCar.cruise_pending = false

    local speed = getCarSpeed(currentCar.handle)
    if speed <= CRUISE.MIN_SPEED then return end

    currentCar.cruise_target_speed = speed + CRUISE.TARGET_SPEED_BONUS
    currentCar.cruise_active = true
    addStuckCarCheck(currentCar.handle, CRUISE.STUCK_CHECK_DISTANCE, CRUISE.STUCK_CHECK_TIME)
end

function updateCruiseControl()
    if not currentCar.cruise_active then return end

    local car = currentCar.handle

    if isCarStuck(car) then
        stopCruise()
        return
    end

    if isButtonPressed(PLAYER_HANDLE, CRUISE.BUTTON_SQUARE) or isButtonPressed(PLAYER_HANDLE, CRUISE.BUTTON_CROSS) then
        stopCruise()
        return
    end

    local speedDiff = currentCar.cruise_target_speed - getCarSpeed(car)
    local buttonOffset = speedDiff < 0.0 and CRUISE.BUTTON_SQUARE_OFFSET or CRUISE.BUTTON_CROSS_OFFSET

    local angle = math.min(math.abs(speedDiff) * CRUISE.SPEED_TO_ANGLE, CRUISE.MAX_ANGLE)
    local value = math.floor(math.sin(math.rad(angle)) * CRUISE.MAX_BUTTON_VALUE)
    mem.setint16(CRUISE.PAD_POINTER + buttonOffset, value, false)
end

-- ============================================================================
-- Камера в транспорте
-- ============================================================================

local CAMERA_MODE = {
    DEFAULT = 3,
    NAMES = { "Выключено", "Дрифт авто", "Все авто", "Весь транспорт" },
}

function getCameraMode()
    return clamp(cfg.settings.camera_mode or CAMERA_MODE.DEFAULT, 0, #CAMERA_MODE.NAMES - 1)
end

function isCameraSettingsActive()
    local car = currentCar.handle
    if not car then return false end

    local mode = getCameraMode()
    if mode == 0 then return false end
    if mode == 1 then return currentCar.stock_profile ~= nil end
    if mode == 2 then return currentCar.is_automobile == true end

    return true
end

local FOV = {
    DEFAULT = 70,
    MIN = 70,
    MAX = 100,
    LERP_TIME = 600000,
    REFRESH_INTERVAL = 300,
    applied = nil,
    applied_at = 0,
}

function getFov()
    return clamp(round(cfg.settings.fov or FOV.DEFAULT), FOV.MIN, FOV.MAX)
end

function applyFov()
    if not isPlayerPlaying(PLAYER_HANDLE) or not isCameraSettingsActive() then
        resetFov()
        return
    end

    local fov = getFov()
    local now = os.clock()
    if FOV.applied ~= fov or (now - FOV.applied_at) >= FOV.REFRESH_INTERVAL then
        cameraSetLerpFov(fov, fov, FOV.LERP_TIME, true)
        FOV.applied = fov
        FOV.applied_at = now
    end
end

function resetFov()
    if not FOV.applied then return end

    cameraSetLerpFov(FOV.DEFAULT, FOV.DEFAULT, 100, false)
    FOV.applied = nil
end

function setFov(value)
    cfg.settings.fov = clamp(round(value), FOV.MIN, FOV.MAX)
    saveConfig(cfg)
    applyFov()
end

local CAM_HEIGHT = {
    TABLES = { 0x8CC41C, 0x8CC430, 0x8CC444 },
    COUNT = 5,
    DEFAULT = 0,
    MIN = 0,
    MAX = 0.50,
    SLIDER_MAX = 50,
    SCALE = 100,
    delta = 0,
    original = {},
}

function getCameraHeight()
    return clamp(cfg.settings.camera_height or CAM_HEIGHT.DEFAULT, CAM_HEIGHT.MIN, CAM_HEIGHT.MAX)
end

function captureCameraHeightDefaults()
    if next(CAM_HEIGHT.original) ~= nil then return end

    for _, base in ipairs(CAM_HEIGHT.TABLES) do
        for i = 0, CAM_HEIGHT.COUNT - 1 do
            local addr = base + i * 4
            CAM_HEIGHT.original[addr] = mem.getfloat(addr, false)
        end
    end
end

function setCameraHeight(delta)
    if CAM_HEIGHT.delta == delta then return end

    captureCameraHeightDefaults()
    for addr, value in pairs(CAM_HEIGHT.original) do
        mem.setfloat(addr, value + delta, true)
    end

    CAM_HEIGHT.delta = delta
end

function applyCameraHeight()
    setCameraHeight(isCameraSettingsActive() and getCameraHeight() or 0)
end

-- ============================================================================
-- Детали кузова
-- ============================================================================

local BODY_PARTS = {
    { id = "front_bumper", name = "Передний бампер", kind = "panel", index = 5, node = 12 },
    { id = "rear_bumper", name = "Задний бампер", kind = "panel", index = 6, node = 13 },
    { id = "hood", name = "Капот", kind = "door", index = 0, node = 16 },
    { id = "trunk", name = "Багажник", kind = "door", index = 1, node = 17 },
}

local BODY_DAMAGE = {
    MANAGER = 0x5A0,
    DOORS = 0x09,
    PANELS = 0x14,
    NODES = 0x648,
    PANEL_MISSING = 3,
    DOOR_MISSING = 4,
}

function getBodyPartInstalled(part, ptr)
    if ptr == 0 then return nil end

    local node = mem.getuint32(ptr + BODY_DAMAGE.NODES + part.node * 4, false)
    if node == 0 then return nil end

    local manager = ptr + BODY_DAMAGE.MANAGER

    if part.kind == "door" then
        local state = mem.getuint8(manager + BODY_DAMAGE.DOORS + part.index, false)
        return state ~= BODY_DAMAGE.DOOR_MISSING
    end

    local panels = mem.getuint32(manager + BODY_DAMAGE.PANELS, false)
    local state = math.floor(panels / 2 ^ (4 * part.index)) % 16
    return state ~= BODY_DAMAGE.PANEL_MISSING
end

function setBodyPart(part, installed)
    local car = currentCar.handle

    if part.kind == "door" then
        if installed then
            fixCarDoor(car, part.index)
        else
            popCarDoor(car, part.index, false)
        end
    else
        if installed then
            fixCarPanel(car, part.index)
        else
            popCarPanel(car, part.index, false)
        end
    end
end

function repairCarBody()
    if not currentCar.is_automobile then return end

    local car = currentCar.handle

    for door = 0, 5 do
        fixCarDoor(car, door)
    end

    for panel = 0, 6 do
        fixCarPanel(car, panel)
    end
end

-- ============================================================================
-- Фары
-- ============================================================================

local HEADLIGHT = {
    MAIN_ADDR = { 0x6E1689, 0x6E1687, 0x6E1685 },
    OTHER_ADDR = { 0x6E1560, 0x6E155E, 0x6E1556 },
}

local STROBES = {
    SET_LIGHT_STATUS = 0x6C2100,
    DAMAGE_MANAGER = 0x5A0,
    LIGHT_LEFT = 0,
    LIGHT_RIGHT = 1,
    LIGHT_OK = 0,
    LIGHT_OFF = 3,
    FORCE_LIGHTS_ON = 2,
    LIGHTS_NORMAL = 0,
    PATTERNS = {
        {
            { left = true, right = false, delay = 600 },
            { left = false, right = true, delay = 600 },
        },
        {
            { left = true, right = true, delay = 600 },
            { left = false, right = false, delay = 600 },
        },
        {
            { left = true, right = true, delay = 1200 },
            { left = false, right = true, delay = 350 },
            { left = true, right = true, delay = 350 },
            { left = true, right = false, delay = 350 },
            { left = true, right = true, delay = 700 },
            { left = false, right = false, delay = 350 },
            { left = true, right = true, delay = 350 },
            { left = false, right = false, delay = 350 },
        },
        {
            { left = true, right = false, delay = 450 },
            { left = false, right = true, delay = 450 },
            { left = true, right = false, delay = 450 },
            { left = false, right = true, delay = 450 },
            { left = true, right = true, delay = 350 },
            { left = false, right = false, delay = 350 },
            { left = true, right = true, delay = 350 },
            { left = false, right = false, delay = 600 },
        },
        {
            { left = true, right = false, delay = 350 },
            { left = true, right = true, delay = 350 },
            { left = false, right = true, delay = 450 },
            { left = false, right = false, delay = 350 },
            { left = true, right = false, delay = 350 },
            { left = true, right = true, delay = 550 },
            { left = false, right = true, delay = 350 },
            { left = true, right = false, delay = 400 },
            { left = false, right = false, delay = 700 },
            { left = true, right = true, delay = 350 },
            { left = false, right = false, delay = 350 },
            { left = true, right = false, delay = 350 },
            { left = false, right = true, delay = 350 },
            { left = false, right = false, delay = 900 },
            { left = true, right = true, delay = 400 },
            { left = true, right = false, delay = 350 },
            { left = false, right = true, delay = 600 },
            { left = false, right = false, delay = 450 },
        },
    },
    enabled = false,
    active = false,
    car = nil,
    thread = nil,
}

function applyHeadlightColor()
    local color = cfg.tuning.headlight_color
    local rgb = { color.r, color.g, color.b }

    for i = 1, 3 do
        mem.setuint8(HEADLIGHT.MAIN_ADDR[i], rgb[i], true)
        mem.setuint8(HEADLIGHT.OTHER_ADDR[i], rgb[i], true)
    end
end

function isStrobeCar(car)
    return currentCar.handle == car and currentCar.is_automobile == true and currentCar.is_driver == true
end

function setCarLightStatus(car, light, status)
    callMethod(STROBES.SET_LIGHT_STATUS, getCarPointer(car) + STROBES.DAMAGE_MANAGER, 2, 0, light, status)
end

function setStrobeLights(car, leftOn, rightOn)
    setCarLightStatus(car, STROBES.LIGHT_LEFT, leftOn and STROBES.LIGHT_OK or STROBES.LIGHT_OFF)
    setCarLightStatus(car, STROBES.LIGHT_RIGHT, rightOn and STROBES.LIGHT_OK or STROBES.LIGHT_OFF)
end

function restoreStrobeLights(car)
    if not doesVehicleExist(car) then return end

    forceCarLights(car, STROBES.LIGHTS_NORMAL)
    setStrobeLights(car, true, true)
end

function runStrobeMode(mode, car)
    local pattern = STROBES.PATTERNS[mode]
    if not pattern then return end

    while true do
        for _, step in ipairs(pattern) do
            if not isStrobeCar(car) or not isCarEngineOn(car) or not STROBES.enabled then return end

            forceCarLights(car, STROBES.FORCE_LIGHTS_ON)
            setStrobeLights(car, step.left, step.right)
            wait(step.delay)
        end
    end
end

function stopStrobeMode()
    if STROBES.thread then
        STROBES.thread:terminate()
        STROBES.thread = nil
    end

    if STROBES.car then
        restoreStrobeLights(STROBES.car)
        STROBES.car = nil
    end

    STROBES.active = false
end

function applyStrobeSettings()
    stopStrobeMode()

    local car = currentCar.handle
    STROBES.active = isStrobeCar(car) and isCarEngineOn(car) and STROBES.enabled
    if not STROBES.active then return end

    STROBES.car = car
    STROBES.thread = lua_thread.create(runStrobeMode, cfg.tuning.strobe_mode, car)
end

function toggleStrobeMode()
    if not isStrobeCar(currentCar.handle) then return end

    STROBES.enabled = not STROBES.enabled
    applyStrobeSettings()
end

function updateStrobes()
    local car = currentCar.handle
    local engineOn = car ~= nil and isCarEngineOn(car)

    if engineOn and not isInputBlocked() and isKeyJustPressed(cfg.keys.strobe_toggle.value) then
        toggleStrobeMode()
    end

    if STROBES.enabled and not engineOn then
        STROBES.enabled = false
    end

    if isStrobeCar(car) and engineOn and STROBES.enabled then
        if not STROBES.active or STROBES.car ~= car then
            applyStrobeSettings()
        end
    elseif STROBES.active then
        stopStrobeMode()
    end
end

-- ============================================================================
-- Неоны
-- ============================================================================

local NEON = {
    MODELS = { 18647, 18648 },
    CHECK_INTERVAL = 300,
    OFF = { 0, 0, 0 },
    GET_2D_EFFECT = 0x4C4C70,
    GET_2D_EFFECT_ATOMIC = 0x734880,
    MODEL_INFO_2DFX_COUNT = 0x0D,
    MODEL_INFO_RW_OBJECT = 0x1C,
    EFFECT_TYPE = 0x0C,
    EFFECT_LIGHT_COLOR = 0x10,
    EFFECT_LIGHT_RANGE = 0x18,
    EFFECT_LIGHT_SIZE = 0x1C,
    EFFECT_LIGHT = 0,
    ATOMIC_GEOMETRY = 0x18,
    GEOMETRY_MATERIALS = 0x20,
    GEOMETRY_MATERIALS_COUNT = 0x24,
    MATERIAL_COLOR = 0x04,
    RW_ATOMIC = 1,
    RW_CLUMP = 2,
    RW_GEOMETRY = 8,
    cars = {},
    thread = nil,
    last_check = 0,
    PATTERNS = {
        {
            { a = true, b = true, delay = 500 },
        },
        {
            { a = true, b = false, delay = 500 },
            { a = false, b = true, delay = 500 },
        },
        {
            { a = true, b = true, delay = 150 },
            { a = false, b = false, delay = 90 },
            { a = true, b = true, delay = 90 },
            { a = false, b = false, delay = 650 },
        },
        {
            { a = 1, b = 2, delay = 1000 },
            { a = 2, b = 1, delay = 1000 },
        },
        {
            { a = true, b = false, delay = 60 },
            { a = false, b = false, delay = 60 },
            { a = true, b = false, delay = 60 },
            { a = false, b = false, delay = 60 },
            { a = true, b = false, delay = 60 },
            { a = false, b = false, delay = 120 },
            { a = false, b = true, delay = 60 },
            { a = false, b = false, delay = 60 },
            { a = false, b = true, delay = 60 },
            { a = false, b = false, delay = 60 },
            { a = false, b = true, delay = 60 },
            { a = false, b = false, delay = 120 },
        },
        {
            { a = 1, b = 2, delay = 120 },
            { a = 2, b = 1, delay = 120 },
            { a = 1, b = 2, delay = 120 },
            { a = 2, b = 1, delay = 120 },
            { a = 1, b = 2, delay = 120 },
            { a = 2, b = 1, delay = 120 },
            { a = 1, b = 2, delay = 120 },
            { a = 2, b = 1, delay = 120 },
            { a = false, b = false, delay = 250 },
        },
        {
            { a = true, b = false, delay = 100 },
            { a = true, b = true, delay = 100 },
            { a = false, b = true, delay = 100 },
            { a = true, b = true, delay = 100 },
            { a = false, b = true, delay = 100 },
            { a = false, b = false, delay = 200 },
            { a = false, b = true, delay = 100 },
            { a = true, b = true, delay = 100 },
            { a = true, b = false, delay = 100 },
            { a = true, b = true, delay = 100 },
            { a = true, b = false, delay = 100 },
            { a = false, b = false, delay = 200 },
        },
        {
            { a = 1, b = false, delay = 90 },
            { a = false, b = false, delay = 70 },
            { a = 1, b = false, delay = 90 },
            { a = false, b = 2, delay = 90 },
            { a = false, b = false, delay = 70 },
            { a = false, b = 2, delay = 90 },
            { a = 1, b = 2, delay = 130 },
            { a = false, b = false, delay = 80 },
            { a = 1, b = 2, delay = 130 },
            { a = false, b = false, delay = 300 },
        },
        {
            { a = 1, b = 2, delay = 160 },
            { a = false, b = 2, delay = 100 },
            { a = 1, b = false, delay = 140 },
            { a = false, b = false, delay = 80 },
            { a = 2, b = 1, delay = 200 },
            { a = 2, b = false, delay = 120 },
            { a = false, b = 1, delay = 160 },
            { a = 1, b = 2, delay = 120 },
            { a = false, b = false, delay = 80 },
            { a = false, b = 2, delay = 200 },
            { a = 1, b = 2, delay = 140 },
            { a = 1, b = false, delay = 100 },
            { a = false, b = 1, delay = 140 },
            { a = 2, b = 1, delay = 200 },
            { a = false, b = false, delay = 500 },
        },
    },
}

function getNeonModelAtomic(rwObject)
    local rwType = mem.getuint8(rwObject, false)
    if rwType == NEON.RW_ATOMIC then return rwObject end
    if rwType == NEON.RW_CLUMP then return callFunction(NEON.GET_2D_EFFECT_ATOMIC, 1, 0, rwObject) end
    return 0
end

function setNeonModelColor(model, r, g, b)
    local modelInfo = mem.getuint32(MODEL_INFO.ARRAY + model * 4, false)
    if modelInfo == 0 then return false end

    local rwObject = mem.getuint32(modelInfo + NEON.MODEL_INFO_RW_OBJECT, false)
    if rwObject == 0 then return false end

    local size = cfg.tuning.neon.size
    local effectsCount = mem.getuint8(modelInfo + NEON.MODEL_INFO_2DFX_COUNT, false)
    for i = 0, effectsCount - 1 do
        local effect = callMethod(NEON.GET_2D_EFFECT, modelInfo, 1, 0, i)
        if effect ~= 0 and mem.getuint8(effect + NEON.EFFECT_TYPE, false) == NEON.EFFECT_LIGHT then
            mem.setuint8(effect + NEON.EFFECT_LIGHT_COLOR, r, true)
            mem.setuint8(effect + NEON.EFFECT_LIGHT_COLOR + 1, g, true)
            mem.setuint8(effect + NEON.EFFECT_LIGHT_COLOR + 2, b, true)
            mem.setfloat(effect + NEON.EFFECT_LIGHT_RANGE, 0.0, true)
            mem.setfloat(effect + NEON.EFFECT_LIGHT_SIZE, size, true)
        end
    end

    local atomic = getNeonModelAtomic(rwObject)
    if atomic == 0 then return true end
    local geometry = mem.getuint32(atomic + NEON.ATOMIC_GEOMETRY, false)
    if geometry == 0 or mem.getuint8(geometry, false) ~= NEON.RW_GEOMETRY then return true end

    local materials = mem.getuint32(geometry + NEON.GEOMETRY_MATERIALS, false)
    local materialsCount = mem.getint32(geometry + NEON.GEOMETRY_MATERIALS_COUNT, false)
    if materials == 0 or materialsCount < 1 or materialsCount > 16 then return true end
    for i = 0, materialsCount - 1 do
        local material = mem.getuint32(materials + i * 4, false)
        if material ~= 0 then
            mem.setuint8(material + NEON.MATERIAL_COLOR, r, true)
            mem.setuint8(material + NEON.MATERIAL_COLOR + 1, g, true)
            mem.setuint8(material + NEON.MATERIAL_COLOR + 2, b, true)
        end
    end

    return true
end

function getNeonColor(slot)
    local c = cfg.tuning.neon["color" .. slot]
    return { c.r, c.g, c.b }
end

function applyNeonColor(slot, color)
    return setNeonModelColor(NEON.MODELS[slot], color[1], color[2], color[3])
end

function getNeonStepColor(value, ownSlot)
    if value == true then return getNeonColor(ownSlot) end
    if value == 1 or value == 2 then return getNeonColor(value) end
    return NEON.OFF
end

function runNeonMode(mode)
    local pattern = NEON.PATTERNS[mode]

    if not pattern then
        for _ = 1, 50 do
            local ok1 = applyNeonColor(1, getNeonColor(1))
            local ok2 = applyNeonColor(2, getNeonColor(2))
            if ok1 and ok2 then return end
            wait(100)
        end
        return
    end

    while true do
        for _, step in ipairs(pattern) do
            applyNeonColor(1, getNeonStepColor(step.a, 1))
            applyNeonColor(2, getNeonStepColor(step.b, 2))
            wait(step.delay)
        end
    end
end

function stopNeonMode()
    if NEON.thread then
        NEON.thread:terminate()
        NEON.thread = nil
    end
end

function hasNeons()
    return next(NEON.cars) ~= nil
end

function applyNeonSettings()
    stopNeonMode()
    if hasNeons() then
        NEON.thread = lua_thread.create(runNeonMode, cfg.tuning.neon.mode)
    end
end

function attachNeonToCar(car, entry)
    local pos = CARS[entry.model].neon
    attachObjectToCar(entry.objects[1], car, -pos.x, pos.y, pos.z, 0.0, 0.0, 0.0)
    attachObjectToCar(entry.objects[2], car, pos.x, pos.y, pos.z, 0.0, 0.0, 0.0)
end

function createNeonCar(car, model)
    local x, y, z = getCarCoordinates(car)
    local objects = {}
    for i = 1, #NEON.MODELS do
        objects[i] = createObject(NEON.MODELS[i], x, y, z)
    end

    NEON.cars[car] = { objects = objects, model = model }
    attachNeonToCar(car, NEON.cars[car])
end

function removeNeonCar(car)
    local entry = NEON.cars[car]
    if not entry then return end

    for i = 1, #entry.objects do
        deleteObject(entry.objects[i])
    end
    NEON.cars[car] = nil

    if not hasNeons() then stopNeonMode() end
end

function toggleNeon()
    local car = currentCar.handle

    if NEON.cars[car] then
        removeNeonCar(car)
    elseif CARS[currentCar.model] then
        createNeonCar(car, currentCar.model)
        applyNeonSettings()
    end
end

function checkNeonCars()
    for car in pairs(NEON.cars) do
        if not doesVehicleExist(car) then
            removeNeonCar(car)
        end
    end
end

function ev.onVehicleStreamOut(vehicleId)
    local ok, car = sampGetCarHandleBySampVehicleId(vehicleId)
    if ok then removeNeonCar(car) end
end

function updateNeon()
    if currentCar.handle and not isInputBlocked() and isKeyJustPressed(cfg.keys.neon_toggle.value) then
        toggleNeon()
    end

    local now = os.clock()
    if (now - NEON.last_check) * 1000 >= NEON.CHECK_INTERVAL then
        NEON.last_check = now
        checkNeonCars()
    end
end

-- ============================================================================
-- Интерфейс (mimgui)
-- ============================================================================

function hex(h, a)
    h = h:gsub("#", "")
    local r = tonumber(h:sub(1, 2), 16) / 255
    local g = tonumber(h:sub(3, 4), 16) / 255
    local b = tonumber(h:sub(5, 6), 16) / 255
    return imgui.ImVec4(r, g, b, a or 1.0)
end

local fonts = {}

local ui = {
    badge_w = 92,
    headlight_color = imgui.new.float[4](
        cfg.tuning.headlight_color.r / 255,
        cfg.tuning.headlight_color.g / 255,
        cfg.tuning.headlight_color.b / 255,
        1.0
    ),
    camber_front = imgui.new.int(clamp(cfg.tuning.camber.front, 0, CAMBER.MAX_DEG)),
    camber_back = imgui.new.int(clamp(cfg.tuning.camber.back, 0, CAMBER.MAX_DEG)),
    neon_color1 = imgui.new.float[4](
        cfg.tuning.neon.color1.r / 255,
        cfg.tuning.neon.color1.g / 255,
        cfg.tuning.neon.color1.b / 255,
        1.0
    ),
    neon_color2 = imgui.new.float[4](
        cfg.tuning.neon.color2.r / 255,
        cfg.tuning.neon.color2.g / 255,
        cfg.tuning.neon.color2.b / 255,
        1.0
    ),
    neon_mode = imgui.new.int(clamp(cfg.tuning.neon.mode, 1, #NEON.PATTERNS)),
    neon_size = imgui.new.float(clamp(cfg.tuning.neon.size, 0.1, 3.0)),
    fov = imgui.new.int(getFov()),
    camera_height = imgui.new.int(round(getCameraHeight() * CAM_HEIGHT.SCALE)),
}

local sharedSizes = {
    window_padding = imgui.ImVec2(14, 14),
    frame_padding = imgui.ImVec2(10, 6),
    item_spacing = imgui.ImVec2(10, 9),
    item_inner_spacing = imgui.ImVec2(8, 6),
    scrollbar = 10.0,
    grab_min = 12.0,
    window_border = 1.0,
    child_border = 0.0,
    popup_border = 1.0,
    frame_border = 0.0,
}

local sharedRounding = {
    window = 10.0,
    child = 8.0,
    frame = 6.0,
    popup = 8.0,
    scrollbar = 10.0,
    grab = 6.0,
    tab = 6.0,
}

local themes = {
    shibuya_rain = {
        name = "Shibuya Rain",
        colors = {
            background = hex("#050B14"),
            surface = hex("#0D1727"),
            surface_on = hex("#091C28"),
            badge = hex("#131F33"),
            badge_hover = hex("#1A2A3F"),
            badge_active = hex("#203350"),
            line = hex("#1A2A3F"),
            window_border = hex("#0B7F94"),
            foreground = hex("#E8F0F6"),
            muted = hex("#7A93A6"),
            accent = hex("#0A7D95"),
            accent_hover = hex("#0E94AF"),
            accent_active = hex("#086A7E"),
            accent_hi = hex("#22C3DE"),
            accent_hi_hover = hex("#5ADCEF"),
            toggle_off = hex("#203350"),
            toggle_off_hover = hex("#294267"),
            toggle_knob_off = hex("#A8B8C7"),
            success = hex("#2FD39A"),
            warn = hex("#F2B441"),
            danger = hex("#FF6B78"),
            accent_soft = hex("#0A7D95", 0.35),
            accent_strong = hex("#0A7D95", 0.70),
            accent_hi_soft = hex("#22C3DE", 0.30),
            accent_hi_strong = hex("#22C3DE", 0.60),
            overlay = hex("#050B14", 0.65),
            background_faded = hex("#050B14", 0.75),
            transparent = hex("#000000", 0.00),
        },
        sizes = sharedSizes,
        rounding = sharedRounding,
    },
    sakura_neon = {
        name = "Sakura Neon",
        colors = {
            background = hex("#150913"),
            surface = hex("#22101F"),
            surface_on = hex("#2E1229"),
            badge = hex("#2D1829"),
            badge_hover = hex("#3B2036"),
            badge_active = hex("#4C2A47"),
            line = hex("#3B2036"),
            window_border = hex("#D6407F"),
            foreground = hex("#FBEAF3"),
            muted = hex("#AA8AA2"),
            accent = hex("#C42D6E"),
            accent_hover = hex("#DE4585"),
            accent_active = hex("#A3235A"),
            accent_hi = hex("#FF5FA8"),
            accent_hi_hover = hex("#FF8EC0"),
            toggle_off = hex("#4C2A47"),
            toggle_off_hover = hex("#5E3559"),
            toggle_knob_off = hex("#CDAAC3"),
            success = hex("#5CE6B4"),
            warn = hex("#FFC76B"),
            danger = hex("#FF5C7C"),
            accent_soft = hex("#C42D6E", 0.35),
            accent_strong = hex("#C42D6E", 0.70),
            accent_hi_soft = hex("#FF5FA8", 0.30),
            accent_hi_strong = hex("#FF5FA8", 0.60),
            overlay = hex("#150913", 0.65),
            background_faded = hex("#150913", 0.75),
            transparent = hex("#000000", 0.00),
        },
        sizes = sharedSizes,
        rounding = sharedRounding,
    },
    touge_ember = {
        name = "Touge Ember",
        colors = {
            background = hex("#0E0B09"),
            surface = hex("#181310"),
            surface_on = hex("#261910"),
            badge = hex("#211A15"),
            badge_hover = hex("#2D231C"),
            badge_active = hex("#3B2E24"),
            line = hex("#2D231C"),
            window_border = hex("#C2590F"),
            foreground = hex("#F6EDE4"),
            muted = hex("#A39484"),
            accent = hex("#C2590F"),
            accent_hover = hex("#DC6D1F"),
            accent_active = hex("#A04A0B"),
            accent_hi = hex("#FF8A2B"),
            accent_hi_hover = hex("#FFA757"),
            toggle_off = hex("#3B2E24"),
            toggle_off_hover = hex("#4B3B2E"),
            toggle_knob_off = hex("#C4B2A0"),
            success = hex("#5FD98F"),
            warn = hex("#F5D547"),
            danger = hex("#FF5A5F"),
            accent_soft = hex("#C2590F", 0.35),
            accent_strong = hex("#C2590F", 0.70),
            accent_hi_soft = hex("#FF8A2B", 0.30),
            accent_hi_strong = hex("#FF8A2B", 0.60),
            overlay = hex("#0E0B09", 0.65),
            background_faded = hex("#0E0B09", 0.75),
            transparent = hex("#000000", 0.00),
        },
        sizes = sharedSizes,
        rounding = sharedRounding,
    },
}

local THEME_ORDER = { "shibuya_rain", "sakura_neon", "touge_ember" }

function getTheme()
    return themes[cfg.settings.theme] or themes[CONFIG.DEFAULT.theme]
end

function applyTheme(theme)
    local style = imgui.GetStyle()
    local colors = style.Colors
    local clr = imgui.Col

    local c = theme.colors
    local s = theme.sizes
    local r = theme.rounding

    style.WindowTitleAlign = imgui.ImVec2(0.5, 0.5)

    style.WindowRounding = r.window
    style.ChildRounding = r.child
    style.FrameRounding = r.frame
    style.PopupRounding = r.popup
    style.ScrollbarRounding = r.scrollbar
    style.GrabRounding = r.grab
    style.TabRounding = r.tab

    style.WindowBorderSize = s.window_border
    style.ChildBorderSize = s.child_border
    style.PopupBorderSize = s.popup_border
    style.FrameBorderSize = s.frame_border

    style.WindowPadding = s.window_padding
    style.FramePadding = s.frame_padding
    style.ItemSpacing = s.item_spacing
    style.ItemInnerSpacing = s.item_inner_spacing
    style.ScrollbarSize = s.scrollbar
    style.GrabMinSize = s.grab_min

    colors[clr.Text] = c.foreground
    colors[clr.TextDisabled] = c.muted

    colors[clr.WindowBg] = c.background
    colors[clr.ChildBg] = c.surface
    colors[clr.PopupBg] = c.surface
    colors[clr.Border] = c.window_border
    colors[clr.BorderShadow] = c.transparent

    colors[clr.TitleBg] = c.background
    colors[clr.TitleBgActive] = c.surface
    colors[clr.TitleBgCollapsed] = c.background_faded
    colors[clr.MenuBarBg] = c.surface

    colors[clr.FrameBg] = c.badge
    colors[clr.FrameBgHovered] = c.badge_hover
    colors[clr.FrameBgActive] = c.badge_active

    colors[clr.CheckMark] = c.accent_hi
    colors[clr.SliderGrab] = c.accent_hi
    colors[clr.SliderGrabActive] = c.accent_hi_hover

    colors[clr.Button] = c.accent
    colors[clr.ButtonHovered] = c.accent_hover
    colors[clr.ButtonActive] = c.accent_active

    colors[clr.Header] = c.accent_soft
    colors[clr.HeaderHovered] = c.accent_strong
    colors[clr.HeaderActive] = c.accent

    colors[clr.Separator] = c.line
    colors[clr.SeparatorHovered] = c.accent_hover
    colors[clr.SeparatorActive] = c.accent_hi

    colors[clr.ScrollbarBg] = c.background
    colors[clr.ScrollbarGrab] = c.line
    colors[clr.ScrollbarGrabHovered] = c.accent
    colors[clr.ScrollbarGrabActive] = c.accent_hi

    colors[clr.ResizeGrip] = c.accent_hi_soft
    colors[clr.ResizeGripHovered] = c.accent_hi_strong
    colors[clr.ResizeGripActive] = c.accent_hi

    colors[clr.Tab] = c.badge
    colors[clr.TabHovered] = c.accent_hover
    colors[clr.TabActive] = c.accent
    colors[clr.TabUnfocused] = c.surface
    colors[clr.TabUnfocusedActive] = c.accent_active

    colors[clr.PlotLines] = c.accent
    colors[clr.PlotLinesHovered] = c.accent_hi
    colors[clr.PlotHistogram] = c.accent_hi
    colors[clr.PlotHistogramHovered] = c.accent_hi_hover

    colors[clr.TextSelectedBg] = c.accent_hi_soft
    colors[clr.NavHighlight] = c.accent_hi
    colors[clr.ModalWindowDimBg] = c.overlay
end

local components = {}

function components.Section(title)
    local colors = getTheme().colors
    local dl = imgui.GetWindowDrawList()
    local start = imgui.GetCursorScreenPos()
    local avail = imgui.GetContentRegionAvail().x

    imgui.TextDisabled(title)

    local rmin = imgui.GetItemRectMin()
    local rmax = imgui.GetItemRectMax()
    local y = math.floor((rmin.y + rmax.y) / 2) + 0.5

    dl:AddLine(
        imgui.ImVec2(rmax.x + 8, y),
        imgui.ImVec2(start.x + avail, y),
        imgui.GetColorU32Vec4(colors.muted),
        1.0
    )
end

function components.Badge(label, value)
    local colors = getTheme().colors
    local pad_x, pad_y, gap = 8, 4, 6

    imgui.PushFont(fonts.sm)
    local ls = imgui.CalcTextSize(label)
    local vs = imgui.CalcTextSize(value)
    local w = pad_x * 2 + ls.x + gap + vs.x
    local h = pad_y * 2 + ls.y

    local p = imgui.GetCursorScreenPos()
    local dl = imgui.GetWindowDrawList()
    dl:AddRectFilled(p, imgui.ImVec2(p.x + w, p.y + h), imgui.GetColorU32Vec4(colors.badge), 5.0, 15)

    imgui.SetCursorScreenPos(imgui.ImVec2(p.x + pad_x, p.y + pad_y))
    imgui.TextColored(colors.muted, label)
    imgui.SameLine(0, gap)
    imgui.TextColored(colors.foreground, value)
    imgui.PopFont()

    imgui.SetCursorScreenPos(p)
    imgui.Dummy(imgui.ImVec2(w, h))
end

function components.StatusPill(text, color)
    local height, pad_x, gap, dot = 22, 9, 6, 6

    imgui.PushFont(fonts.sm)

    local text_size = imgui.CalcTextSize(text)
    local width = pad_x * 2 + dot + gap + text_size.x

    imgui.SetCursorPosX(imgui.GetWindowContentRegionMax().x - width)

    local dl = imgui.GetWindowDrawList()
    local pos = imgui.GetCursorScreenPos()
    local col_solid = imgui.ColorConvertFloat4ToU32(color)
    local col_bg = imgui.ColorConvertFloat4ToU32(imgui.ImVec4(color.x, color.y, color.z, 0.12))

    dl:AddRectFilled(pos, imgui.ImVec2(pos.x + width, pos.y + height), col_bg, height / 2)
    dl:AddCircleFilled(imgui.ImVec2(pos.x + pad_x + dot / 2, pos.y + height / 2), dot / 2, col_solid, 16)
    dl:AddText(imgui.ImVec2(pos.x + pad_x + dot + gap, pos.y + (height - text_size.y) / 2), col_solid, text)

    imgui.PopFont()

    imgui.Dummy(imgui.ImVec2(width, height))
end

function components.Toggle(id, on, disabled)
    local colors = getTheme().colors
    local w, h, knob_pad = 46, 24, 3

    local p = imgui.GetCursorScreenPos()
    local dl = imgui.GetWindowDrawList()

    local clicked = imgui.InvisibleButton(id, imgui.ImVec2(w, h)) and not disabled
    local hovered = imgui.IsItemHovered() and not disabled

    local track, knob
    if on then
        track = hovered and colors.accent_hi_hover or colors.accent_hi
        knob = colors.background
    else
        track = hovered and colors.toggle_off_hover or colors.toggle_off
        knob = colors.toggle_knob_off
    end

    if disabled then
        track = imgui.ImVec4(track.x, track.y, track.z, track.w * 0.4)
        knob = imgui.ImVec4(knob.x, knob.y, knob.z, knob.w * 0.4)
    end

    local radius = h / 2 - knob_pad
    local knob_x = on and (p.x + w - h / 2) or (p.x + h / 2)

    dl:AddRectFilled(p, imgui.ImVec2(p.x + w, p.y + h), imgui.GetColorU32Vec4(track), h / 2)
    dl:AddCircleFilled(imgui.ImVec2(knob_x, p.y + h / 2), radius, imgui.GetColorU32Vec4(knob), 20)

    return clicked
end

function components.KeyBadge(label)
    local colors = getTheme().colors
    local w, h = ui.badge_w, 28

    local p = imgui.GetCursorScreenPos()
    local dl = imgui.GetWindowDrawList()

    dl:AddRectFilled(p, imgui.ImVec2(p.x + w, p.y + h), imgui.GetColorU32Vec4(colors.background), 5.0)

    dl:AddLine(
        imgui.ImVec2(p.x + 35, p.y + h - 2),
        imgui.ImVec2(p.x + w - 35, p.y + h - 2),
        imgui.GetColorU32Vec4(colors.foreground),
        2.0
    )

    local text_size = imgui.CalcTextSize(label)

    dl:AddText(
        imgui.ImVec2(p.x + (w - text_size.x) / 2, p.y + (h - text_size.y) / 2),
        imgui.GetColorU32Vec4(colors.foreground),
        label
    )

    imgui.Dummy(imgui.ImVec2(w, h))
end

function components.KeySelectButton(id, label, listening)
    local colors = getTheme().colors
    local w, h = ui.badge_w, 28

    local border = listening and colors.accent_hi or colors.line
    local hover = listening and colors.background or colors.surface

    local text_color = colors.foreground
    if listening and (os.clock() % 0.8) >= 0.4 then
        text_color = imgui.ImVec4(colors.foreground.x, colors.foreground.y, colors.foreground.z, 0.0)
    end

    imgui.PushStyleVarFloat(imgui.StyleVar.FrameBorderSize, 1.0)
    imgui.PushStyleVarFloat(imgui.StyleVar.FrameRounding, 5.0)

    imgui.PushStyleColor(imgui.Col.Button, colors.background)
    imgui.PushStyleColor(imgui.Col.ButtonHovered, hover)
    imgui.PushStyleColor(imgui.Col.ButtonActive, colors.badge)
    imgui.PushStyleColor(imgui.Col.Border, border)
    imgui.PushStyleColor(imgui.Col.Text, text_color)

    local clicked = imgui.Button((listening and "???" or label) .. "##" .. id, imgui.ImVec2(w, h))

    imgui.PopStyleColor(5)
    imgui.PopStyleVar(2)

    return clicked
end

function components.VehicleCard()
    local colors = getTheme().colors
    local hasCar = currentCar.handle ~= nil

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##vehicle_card", imgui.ImVec2(0, 168), true, flags) then
        imgui.PushFont(fonts.lg)
        local title_y = imgui.GetCursorPosY()
        if hasCar then
            imgui.Text(currentCar.name)
        else
            imgui.TextDisabled("Нет информации")
        end
        imgui.PopFont()

        local after_title_y = imgui.GetCursorPosY()
        imgui.SetCursorPosY(title_y + 2)
        if not hasCar then
            components.StatusPill("N/A", colors.muted)
        elseif currentCar.stock_profile then
            components.StatusPill("Дрифт доступен", colors.success)
        else
            components.StatusPill("Дрифт недоступен", colors.warn)
        end
        imgui.SetCursorPosY(after_title_y + 6)

        components.Badge("ID", hasCar and tostring(currentCar.model) or "-")
        imgui.SameLine(0, 6)
        components.Badge("Handling", hasCar and tostring(currentCar.handling_id) or "-")
        imgui.SameLine(0, 6)
        components.Badge("Max Speed", hasCar and tostring(currentCar.max_speed) or "-")
        imgui.SameLine(0, 6)
        components.Badge("Drive Type", hasCar and currentCar.drive_type or "-")

        imgui.Separator()

        local avail = imgui.GetContentRegionAvail().x
        imgui.Columns(2, "##vehicle_stats", false)
        imgui.SetColumnWidth(0, avail / 2.6)

        imgui.PushFont(fonts.sm)
        local size = 22
        local text_off = (size - imgui.GetTextLineHeight()) / 2

        imgui.TextColored(colors.muted, "Цвет")

        local row_y = imgui.GetCursorPosY()

        local color1 = hasCar and getVehicleColorRGB(currentCar.primary_color) or colors.surface
        local color2 = hasCar and getVehicleColorRGB(currentCar.secondary_color) or colors.surface

        imgui.ColorButton("##color_1", color1, imgui.ColorEditFlags.NoAlpha, imgui.ImVec2(size, size))
        imgui.SameLine(0, 6)
        imgui.SetCursorPosY(row_y + text_off)
        imgui.Text(hasCar and tostring(currentCar.primary_color) or "-")

        imgui.SameLine(0, 12)
        imgui.SetCursorPosY(row_y)
        imgui.ColorButton("##color_2", color2, imgui.ColorEditFlags.NoAlpha, imgui.ImVec2(size, size))
        imgui.SameLine(0, 6)
        imgui.SetCursorPosY(row_y + text_off)
        imgui.Text(hasCar and tostring(currentCar.secondary_color) or "-")

        imgui.NextColumn()

        local hp = currentCar.hp
        local ratio = hp and hp / 1000 or 0

        imgui.TextColored(colors.muted, "Состояние (HP)")

        imgui.SetCursorPosY(row_y + (22 - imgui.GetTextLineHeight()) / 2)
        imgui.TextColored(colors.foreground, hp and string.format("%d / %d", hp, 1000) or "- / -")
        imgui.PopFont()

        imgui.SetCursorPosY(row_y + 22 + 10)
        imgui.PushStyleColor(imgui.Col.FrameBg, colors.badge)
        imgui.PushStyleColor(imgui.Col.PlotHistogram, ratio < 0.4 and colors.danger or ratio < 0.7 and colors.warn or colors.accent_hi)
        imgui.PushStyleVarFloat(imgui.StyleVar.FrameRounding, 3.0)
        imgui.ProgressBar(ratio, imgui.ImVec2(-1, 6), "")
        imgui.PopStyleVar()
        imgui.PopStyleColor(2)

        imgui.Columns(1)
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.DriftCard()
    local colors = getTheme().colors
    local enabled = DRIFT.enabled

    local hasCar = currentCar.handle ~= nil
    local supported = hasCar and currentCar.stock_profile ~= nil
    local isDriver = hasCar and currentCar.is_driver == true
    local available = enabled or (supported and isDriver)

    local key_name = keys.id_to_name(cfg.keys.drift_toggle.value) or "-"

    local card_h = 62
    local toggle_w, toggle_h = 46, 24
    local gap = 14

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, enabled and colors.accent_hi or colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, enabled and colors.surface_on or colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##drift_card", imgui.ImVec2(0, card_h), true, flags) then
        local origin = imgui.GetCursorPos()
        local avail = imgui.GetContentRegionAvail().x
        local content_h = imgui.GetContentRegionAvail().y

        imgui.SetCursorPos(imgui.ImVec2(origin.x, origin.y + (content_h - toggle_h) / 2))
        if components.Toggle("##drift_toggle", enabled, not available) then
            toggleDriftMode()
        end

        imgui.PushFont(fonts.lg)
        local title_h = imgui.GetTextLineHeight()
        imgui.PopFont()

        imgui.PushFont(fonts.sm)
        local sub_h = imgui.GetTextLineHeight()
        imgui.PopFont()

        local text_x = origin.x + toggle_w + gap
        local block_h = title_h + 2 + sub_h
        local text_y = origin.y + (content_h - block_h) / 2

        imgui.SetCursorPos(imgui.ImVec2(text_x, text_y))
        imgui.PushFont(fonts.lg)
        imgui.Text("Режим дрифта")
        imgui.PopFont()

        imgui.SetCursorPos(imgui.ImVec2(text_x, text_y + title_h + 2))
        imgui.PushFont(fonts.sm)
        if enabled then
            imgui.TextColored(colors.accent_hi, "Включён · хендлинг изменён")
        elseif not hasCar then
            imgui.TextColored(colors.warn, "Доступно только в авто")
        elseif not supported then
            imgui.TextColored(colors.warn, "Недоступно для данного т/с")
        elseif not isDriver then
            imgui.TextColored(colors.warn, "Доступно только водителю")
        else
            imgui.TextColored(colors.muted, "Выключен")
        end
        imgui.PopFont()

        local key_w, key_h = ui.badge_w, 28
        imgui.SetCursorPos(imgui.ImVec2(origin.x + avail - key_w, origin.y + (content_h - key_h) / 2))

        components.KeyBadge(key_name)
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

local driftCars = {}
for model, car in pairs(CARS) do
    driftCars[#driftCars + 1] = { model = model, name = car.name }
end
table.sort(driftCars, function(a, b) return a.model < b.model end)

function components.DriftCarsList()
    local theme = getTheme()
    local colors = theme.colors
    local card_h = 200
    local item_h = 56
    local item_gap = 8
    local scrollbar_w = theme.sizes.scrollbar

    if not imgui.CollapsingHeader("Список дрифт авто (" .. #driftCars .. ")") then return end

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    if imgui.BeginChild("##drift_cars_card", imgui.ImVec2(0, card_h), true, 0) then
        imgui.Columns(3, "##drift_cars_grid", false)

        for _, entry in ipairs(driftCars) do
            local item_w = imgui.GetColumnWidth(imgui.GetColumnIndex()) - item_gap - scrollbar_w
            local p = imgui.GetCursorScreenPos()
            local dl = imgui.GetWindowDrawList()
            local rect_max = imgui.ImVec2(p.x + item_w, p.y + item_h)
            local rounding = theme.rounding.frame
            local border = entry.model == currentCar.model and colors.accent_hi or colors.line

            dl:AddRectFilled(p, rect_max, imgui.GetColorU32Vec4(colors.badge), rounding)
            dl:AddRect(p, rect_max, imgui.GetColorU32Vec4(border), rounding)

            local id_text = tostring(entry.model)

            imgui.PushFont(fonts.lg)
            local name_size = imgui.CalcTextSize(entry.name)
            local name_h = imgui.GetTextLineHeight()
            imgui.PopFont()

            local id_size = imgui.CalcTextSize(id_text)
            local id_h = imgui.GetTextLineHeight()

            local top = p.y + (item_h - (name_h + 2 + id_h)) / 2

            imgui.PushFont(fonts.lg)
            dl:AddText(
                imgui.ImVec2(p.x + (item_w - name_size.x) / 2, top + (name_h - name_size.y) / 2),
                imgui.GetColorU32Vec4(colors.foreground),
                entry.name
            )
            imgui.PopFont()

            dl:AddText(
                imgui.ImVec2(p.x + (item_w - id_size.x) / 2, top + name_h + 2 + (id_h - id_size.y) / 2),
                imgui.GetColorU32Vec4(colors.muted),
                id_text
            )

            imgui.Dummy(imgui.ImVec2(item_w, item_h))
            imgui.NextColumn()
        end

        imgui.Columns(1)
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.AboutCard()
    local colors = getTheme().colors

    if not imgui.CollapsingHeader("О скрипте") then return end

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    if imgui.BeginChild("##about_card", imgui.ImVec2(0, 350), true, 0) then
        imgui.TextWrapped("Realistic Drift - это скрипт, созданный для более реалистичного и плавного дрифта в SA-MP. В основе лежит настройка хендлинга от Bob Santana.")
        imgui.Spacing()

        imgui.TextWrapped("Главная идея - не гонка за скоростью или преимуществом, а красивый и синхронный парный дрифт. Скрипт помогает удерживать автомобиль в заносе благодаря автоматической подрульке, а управление направлением и скоростью остаётся за игроком. Никаких настроек хендлинга «под себя», которые нарушают баланс между игроками.")
        imgui.Spacing()

        imgui.TextWrapped("Данный скрипт объединяет всё необходимое для комфортного дрифта в одном месте: автоматическую подрульку, сбалансированное ускорение на всех передачах, визуальные настройки автомобиля, неон, стробоскопы, развал и ширина колёс, управление деталями кузова, круиз-контроль и удобный HUD.")
        imgui.Spacing()

        imgui.TextWrapped("Дрифт-режим можно включать и выключать прямо во время движения. Никаких перезаходов в интерьер или переспавна автомобиля.")
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.CommunityCard()
    local theme = getTheme()
    local colors = theme.colors
    local card_h = 84
    local gap = 10
    local tile_h = 52
    local rounding = theme.rounding.frame

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##community_card", imgui.ImVec2(0, card_h), true, flags) then
        local content = imgui.GetContentRegionAvail()
        local tile_w = (content.x - gap) / 2
        local start = imgui.GetCursorScreenPos()
        local y = start.y + (content.y - tile_h) / 2
        local dl = imgui.GetWindowDrawList()

        local links = {
            {
                id = "##community_telegram",
                title = "Telegram",
                subtitle = "Мой канал",
                url = "explorer https://t.me/melvin_costra",
            },
            {
                id = "##community_discord",
                title = "Discord",
                subtitle = "Дрифт-комьюнити",
                url = "explorer https://discord.gg/8UWbY5R",
            },
        }

        for i, link in ipairs(links) do
            local x = start.x + (i - 1) * (tile_w + gap)
            local p = imgui.ImVec2(x, y)
            local p_max = imgui.ImVec2(x + tile_w, y + tile_h)

            imgui.SetCursorScreenPos(p)
            local clicked = imgui.InvisibleButton(link.id, imgui.ImVec2(tile_w, tile_h))
            local hovered = imgui.IsItemHovered()

            local bg = hovered and colors.badge_active or colors.badge
            local border = hovered and colors.accent_hi or colors.line

            dl:AddRectFilled(p, p_max, imgui.GetColorU32Vec4(bg), rounding)
            dl:AddRect(p, p_max, imgui.GetColorU32Vec4(border), rounding)

            local text_x = x + 14
            local center_y = y + tile_h / 2

            local title_size = imgui.CalcTextSize(link.title)
            dl:AddText(imgui.ImVec2(text_x, center_y - title_size.y - 2), imgui.GetColorU32Vec4(colors.foreground), link.title)

            imgui.PushFont(fonts.sm)
            dl:AddText(imgui.ImVec2(text_x, center_y + 2), imgui.GetColorU32Vec4(colors.muted), link.subtitle)
            imgui.PopFont()

            if clicked then
                os.execute(link.url)
            end
        end
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.BodyPartsCard()
    local colors = getTheme().colors
    local line_h = imgui.GetTextLineHeight()
    local toggle_h = 24
    local card_h = 170

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##body_parts_card", imgui.ImVec2(0, card_h), true, flags) then
        local ptr = currentCar.is_automobile and getCarPointer(currentCar.handle) or 0

        imgui.Columns(2, "##body_parts_grid", false)

        for _, part in ipairs(BODY_PARTS) do
            local installed = getBodyPartInstalled(part, ptr)
            local row_y = imgui.GetCursorPosY()

            if components.Toggle("##body_part_" .. part.id, installed == true, installed == nil) then
                setBodyPart(part, not installed)
            end

            imgui.SameLine(0, 8)
            imgui.SetCursorPosY(row_y + (toggle_h - line_h) / 2)
            imgui.Text(part.name)

            imgui.NextColumn()
        end

        imgui.Columns(1)

        imgui.Separator()

        local can_repair = currentCar.is_automobile
        if not can_repair then
            imgui.PushStyleColor(imgui.Col.Button, colors.badge)
            imgui.PushStyleColor(imgui.Col.ButtonHovered, colors.badge)
            imgui.PushStyleColor(imgui.Col.ButtonActive, colors.badge)
            imgui.PushStyleColor(imgui.Col.Text, colors.muted)
        end
        if imgui.Button("Отремонтировать кузов", imgui.ImVec2(-1, 0)) and can_repair then
            repairCarBody()
        end
        if not can_repair then
            imgui.PopStyleColor(4)
        end

        local damage_row_y = imgui.GetCursorPosY()

        if components.Toggle("##visual_damage_disabled", cfg.tuning.visual_damage_disabled) then
            toggleVisualDamage()
        end

        imgui.SameLine(0, 8)
        imgui.SetCursorPosY(damage_row_y + (toggle_h - line_h) / 2)
        imgui.Text("Отключить повреждения (визуально)")
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.WheelsCard()
    local colors = getTheme().colors

    local card_h = 160

    local camber_rows = {
        { id = "camber_front", key = "front", label = "Передние колёса", value = ui.camber_front },
        { id = "camber_back", key = "back", label = "Задние колёса", value = ui.camber_back },
    }

    local width_rows = {
        { id = "wheel_front", key = "front", label = "Широкие передние" },
        { id = "wheel_back", key = "back", label = "Широкие задние" },
    }

    local label_w = 0
    for _, row in ipairs(camber_rows) do
        label_w = math.max(label_w, imgui.CalcTextSize(row.label).x)
    end

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##camber_card", imgui.ImVec2(0, card_h), true, flags) then
        imgui.TextDisabled("Развал")

        local changed = false
        local widthChanged = false

        for _, row in ipairs(camber_rows) do
            local row_x = imgui.GetCursorPosX()

            imgui.AlignTextToFramePadding()
            imgui.Text(row.label)

            imgui.SameLine()
            imgui.SetCursorPosX(row_x + label_w + 20)

            imgui.SetNextItemWidth(-1)
            if imgui.SliderInt("##" .. row.id, row.value, 0, CAMBER.MAX_DEG, "%d°") then
                cfg.tuning.camber[row.key] = row.value[0]
                changed = true
            end
        end

        imgui.Separator()

        local toggle_h, line_h = 24, imgui.GetTextLineHeight()

        imgui.Columns(2, "##wheel_width", false)
        for _, row in ipairs(width_rows) do
            local row_y = imgui.GetCursorPosY()

            if components.Toggle("##" .. row.id, cfg.tuning.width[row.key] == true) then
                cfg.tuning.width[row.key] = cfg.tuning.width[row.key] ~= true
                widthChanged = true
            end

            imgui.SameLine(0, 8)
            imgui.SetCursorPosY(row_y + (toggle_h - line_h) / 2)
            imgui.Text(row.label)

            imgui.NextColumn()
        end
        imgui.Columns(1)

        if changed or widthChanged then
            saveConfig(cfg)
        end
        if changed then
            applyCamber()
        end
        if widthChanged then
            applyWheelWidth()
        end
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.HeadlightsCard()
    local colors = getTheme().colors
    local card_h = 102

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##headlights_card", imgui.ImVec2(0, card_h), true, flags) then
        imgui.AlignTextToFramePadding()
        imgui.Text("Цвет")

        imgui.SameLine(0, 20)

        local color_flags = imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel
        if imgui.ColorEdit3("##headlight_color", ui.headlight_color, color_flags) then
            cfg.tuning.headlight_color.r = round(ui.headlight_color[0] * 255)
            cfg.tuning.headlight_color.g = round(ui.headlight_color[1] * 255)
            cfg.tuning.headlight_color.b = round(ui.headlight_color[2] * 255)
            saveConfig(cfg)
            applyHeadlightColor()
        end

        imgui.SameLine(0, 120)
        imgui.AlignTextToFramePadding()
        imgui.Text("Режим")

        imgui.SameLine(0, 20)
        imgui.SetNextItemWidth(-1)
        if imgui.BeginCombo("##strobe_mode", tostring(cfg.tuning.strobe_mode)) then
            for i = 1, #STROBES.PATTERNS do
                local is_selected = cfg.tuning.strobe_mode == i
                if imgui.Selectable(tostring(i), is_selected) then
                    cfg.tuning.strobe_mode = i
                    saveConfig(cfg)
                    applyStrobeSettings()
                end
                if is_selected then
                    imgui.SetItemDefaultFocus()
                end
            end
            imgui.EndCombo()
        end

        imgui.Separator()

        local key_name = keys.id_to_name(cfg.keys.strobe_toggle.value) or "-"
        local key_h = 28
        local avail_w = imgui.GetContentRegionAvail().x
        local row_y = imgui.GetCursorPosY()
        local row_x = imgui.GetCursorPosX()

        imgui.SetCursorPosY(row_y + (key_h - imgui.GetTextLineHeight()) / 2)
        imgui.TextDisabled("Включить / Выключить стробы")

        imgui.SetCursorPos(imgui.ImVec2(row_x + avail_w - ui.badge_w, row_y))
        components.KeyBadge(key_name)
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.NeonsCard()
    local colors = getTheme().colors
    local card_h = 140

    local label_w = math.max(
        imgui.CalcTextSize("Режим").x,
        imgui.CalcTextSize("Цвет").x
    )

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##neons_card", imgui.ImVec2(0, card_h), true, flags) then
        local col_x = imgui.GetCursorPosX() + label_w + 18

        imgui.AlignTextToFramePadding()
        imgui.Text("Цвет")

        imgui.SameLine()
        imgui.SetCursorPosX(col_x)

        local color_flags = imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel
        if imgui.ColorEdit3("##neon_color_1", ui.neon_color1, color_flags) then
            cfg.tuning.neon.color1.r = round(ui.neon_color1[0] * 255)
            cfg.tuning.neon.color1.g = round(ui.neon_color1[1] * 255)
            cfg.tuning.neon.color1.b = round(ui.neon_color1[2] * 255)
            saveConfig(cfg)
            applyNeonSettings()
        end

        imgui.SameLine(0, 8)
        imgui.AlignTextToFramePadding()
        imgui.TextDisabled("Левый неон")

        imgui.SameLine(0, 24)

        if imgui.ColorEdit3("##neon_color_2", ui.neon_color2, color_flags) then
            cfg.tuning.neon.color2.r = round(ui.neon_color2[0] * 255)
            cfg.tuning.neon.color2.g = round(ui.neon_color2[1] * 255)
            cfg.tuning.neon.color2.b = round(ui.neon_color2[2] * 255)
            saveConfig(cfg)
            applyNeonSettings()
        end

        imgui.SameLine(0, 8)
        imgui.AlignTextToFramePadding()
        imgui.TextDisabled("Правый неон")

        imgui.AlignTextToFramePadding()
        imgui.Text("Режим")

        imgui.SameLine()
        imgui.SetCursorPosX(col_x)

        imgui.SetNextItemWidth(124)
        if imgui.BeginCombo("##neon_mode", tostring(ui.neon_mode[0])) then
            for i = 1, #NEON.PATTERNS do
                local is_selected = ui.neon_mode[0] == i
                if imgui.Selectable(tostring(i), is_selected) then
                    ui.neon_mode[0] = i
                    cfg.tuning.neon.mode = i
                    saveConfig(cfg)
                    applyNeonSettings()
                end
                if is_selected then
                    imgui.SetItemDefaultFocus()
                end
            end
            imgui.EndCombo()
        end

        imgui.SameLine(0, 14)
        imgui.AlignTextToFramePadding()
        imgui.Text("Яркость")

        imgui.SameLine(0, 8)
        imgui.SetNextItemWidth(-1)
        if imgui.InputFloat("##neon_size", ui.neon_size, 0.1, 0.1, "%.2f") then
            cfg.tuning.neon.size = clamp(ui.neon_size[0], 0.1, 3.0)
            saveConfig(cfg)
            applyNeonSettings()
        end
        if imgui.IsItemDeactivatedAfterEdit() then
            ui.neon_size[0] = clamp(ui.neon_size[0], 0.1, 3.0)
        end

        imgui.Separator()

        local key_h = 28
        local avail_w = imgui.GetContentRegionAvail().x
        local row_y = imgui.GetCursorPosY()
        local row_x = imgui.GetCursorPosX()

        imgui.SetCursorPosY(row_y + (key_h - imgui.GetTextLineHeight()) / 2)
        imgui.TextDisabled("Установить / Убрать неоны")

        imgui.SetCursorPos(imgui.ImVec2(row_x + avail_w - ui.badge_w, row_y))
        components.KeyBadge(keys.id_to_name(cfg.keys.neon_toggle.value) or "-")
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

-- ============================================================================
-- HUD
-- ============================================================================

local HUD = {
    WIDTH = 176,
    RIGHT_MARGIN = 18,
    LABEL_WIDTH = 72,
    PADDING = imgui.ImVec2(12, 10),
    MODES = { "Выключено", "Дрифт авто", "Все авто", "Весь транспорт" },
    ITEMS = {
        { key = "drift", label = "DRIFT" },
        { key = "engine", label = "ENGINE" },
        { key = "speed", label = "SPEED" },
        { key = "gear", label = "GEAR" },
        { key = "strobes", label = "STROBES" },
        { key = "neon", label = "NEON" },
        { key = "hp", label = "HP" },
        { key = "no_dmg", label = "NO DMG" },
    },
}

local hudMoving = false

function isHudVisible()
    local mode = cfg.settings.hud.mode
    if mode == 0 or isPauseMenuActive() then return false end

    local car = currentCar.handle
    if not car or not doesVehicleExist(car) or not currentCar.is_driver then return false end

    if mode == 1 then return currentCar.stock_profile ~= nil end
    if mode == 2 then return currentCar.is_automobile end

    return true
end

function components.HudSettingsCard()
    local colors = getTheme().colors
    local h = cfg.settings.hud
    local canMoveHud = isHudVisible()

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##hud_settings_card", imgui.ImVec2(0, 210), true, flags) then
        local line_h = imgui.GetTextLineHeight()
        local current = h.mode + 1

        imgui.SetNextItemWidth(156)
        if imgui.BeginCombo("##hud_mode", HUD.MODES[current]) then
            for i, name in ipairs(HUD.MODES) do
                local selected = current == i
                if imgui.Selectable(name, selected) then
                    h.mode = i - 1
                    saveConfig(cfg)
                end
                if selected then
                    imgui.SetItemDefaultFocus()
                end
            end
            imgui.EndCombo()
        end

        imgui.SameLine(0, 76)
        if not canMoveHud then
            imgui.PushStyleColor(imgui.Col.Button, colors.badge)
            imgui.PushStyleColor(imgui.Col.ButtonHovered, colors.badge)
            imgui.PushStyleColor(imgui.Col.ButtonActive, colors.badge)
            imgui.PushStyleColor(imgui.Col.Text, colors.muted)
        end
        local clicked = imgui.Button("Сменить позицию HUD", imgui.ImVec2(-1, 0))
        if not canMoveHud then
            imgui.PopStyleColor(4)
        end
        if clicked and canMoveHud then
            hudMoving = "pending"
        end

        imgui.Separator()

        local toggle_h = 24

        imgui.Columns(2, "##hud_toggles", false)
        for _, item in ipairs(HUD.ITEMS) do
            local row_y = imgui.GetCursorPosY()
            if components.Toggle("##hud_toggle_" .. item.key, h[item.key] == true) then
                h[item.key] = not h[item.key]
                saveConfig(cfg)
            end

            imgui.SameLine(0, 8)
            imgui.SetCursorPosY(row_y + (toggle_h - line_h) / 2)
            imgui.Text(item.label)

            imgui.NextColumn()
        end
        imgui.Columns(1)
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.CameraCard()
    local colors = getTheme().colors
    local card_h = 140
    local label_fov = "Поле зрения (FOV)"
    local label_height = "Высота камеры"
    local label_w = math.max(imgui.CalcTextSize(label_fov).x, imgui.CalcTextSize(label_height).x)

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##camera_card", imgui.ImVec2(0, card_h), true, flags) then
        local row_x = imgui.GetCursorPosX()

        local combo_w = 156
        local mode = getCameraMode()
        local row_w = imgui.GetContentRegionAvail().x

        imgui.AlignTextToFramePadding()
        imgui.TextDisabled("Режим активации")

        imgui.SameLine()
        imgui.SetCursorPosX(row_x + row_w - combo_w)
        imgui.SetNextItemWidth(combo_w)
        if imgui.BeginCombo("##camera_mode", CAMERA_MODE.NAMES[mode + 1]) then
            for i, name in ipairs(CAMERA_MODE.NAMES) do
                local selected = mode + 1 == i
                if imgui.Selectable(name, selected) then
                    cfg.settings.camera_mode = i - 1
                    saveConfig(cfg)
                end
                if selected then
                    imgui.SetItemDefaultFocus()
                end
            end
            imgui.EndCombo()
        end

        imgui.Separator()

        imgui.AlignTextToFramePadding()
        imgui.Text(label_fov)

        imgui.SameLine()
        imgui.SetCursorPosX(row_x + label_w + 20)

        imgui.SetNextItemWidth(-1)
        if imgui.SliderInt("##fov_slider", ui.fov, FOV.MIN, FOV.MAX, "%d°") then
            setFov(ui.fov[0])
        end

        imgui.SetCursorPosX(row_x)

        imgui.AlignTextToFramePadding()
        imgui.Text(label_height)

        imgui.SameLine()
        imgui.SetCursorPosX(row_x + label_w + 20)

        imgui.SetNextItemWidth(-1)
        if imgui.SliderInt("##camera_height_slider", ui.camera_height, 0, CAM_HEIGHT.SLIDER_MAX, "%d") then
            cfg.settings.camera_height = ui.camera_height[0] / CAM_HEIGHT.SCALE
            saveConfig(cfg)
            applyCameraHeight()
        end
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

local KEYS_ORDER = { "drift_toggle", "cruise_toggle", "neon_toggle", "strobe_toggle" }

function updateKeyListening()
    if not keyListening then return end

    if isKeyJustPressed(keys.VK_ESCAPE) or isKeyJustPressed(keys.VK_RETURN) then
        keyListening = nil
        return
    end

    for vk = keys.VK_BACK, keys.VK_OEM_CLEAR do
        if vk ~= keys.VK_SHIFT and vk ~= keys.VK_CONTROL and vk ~= keys.VK_MENU
            and keys.key_names[vk] and isKeyJustPressed(vk) then
            cfg.keys[keyListening].value = vk
            saveConfig(cfg)
            keyListening = nil
            return
        end
    end
end

function components.KeysCard()
    local colors = getTheme().colors
    local row_h = 28
    local separator_h = 9

    local style = imgui.GetStyle()
    local entries_n = #KEYS_ORDER
    local card_h = style.WindowPadding.y * 2 + entries_n * row_h + (entries_n - 1) * (separator_h + style.ItemSpacing.y)

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse

    if imgui.BeginChild("##keys_card", imgui.ImVec2(0, card_h), true, flags) then
        local text_h = imgui.GetTextLineHeight()

        for i, id in ipairs(KEYS_ORDER) do
            local entry = cfg.keys[id]
            local key_name = keys.id_to_name(entry.value) or "-"

            local avail_w = imgui.GetContentRegionAvail().x
            local row_y = imgui.GetCursorPosY()
            local row_x = imgui.GetCursorPosX()

            imgui.SetCursorPosY(row_y + (row_h - text_h) / 2)
            imgui.Text(entry.label)

            local listening = keyListening == id

            imgui.SetCursorPos(imgui.ImVec2(row_x + avail_w - ui.badge_w, row_y))
            if components.KeySelectButton("key_" .. id, key_name, listening) and not listening then
                keyListening = id
            end

            if i < entries_n then
                imgui.Separator()
            end
        end
    end

    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()
end

function components.InterfaceCard()
    local colors = getTheme().colors
    local card_h = 60
    local pendingTheme = nil

    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, 1.0)
    imgui.PushStyleColor(imgui.Col.Border, colors.line)
    imgui.PushStyleColor(imgui.Col.ChildBg, colors.surface)

    local flags = imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
    if imgui.BeginChild("##interface_card", imgui.ImVec2(0, card_h), true, flags) then
        imgui.AlignTextToFramePadding()
        imgui.Text("Тема")

        imgui.SameLine(0, 150)
        imgui.SetNextItemWidth(-1)

        local current = getTheme()
        if imgui.BeginCombo("##theme_select", current.name) then
            for _, id in ipairs(THEME_ORDER) do
                local selected = cfg.settings.theme == id
                if imgui.Selectable(themes[id].name, selected) then
                    cfg.settings.theme = id
                    saveConfig(cfg)
                    pendingTheme = themes[id]
                end
                if selected then
                    imgui.SetItemDefaultFocus()
                end
            end
            imgui.EndCombo()
        end
    end
    imgui.EndChild()

    imgui.PopStyleColor(2)
    imgui.PopStyleVar()

    if pendingTheme then
        applyTheme(pendingTheme)
    end
end

function drawHudRow(label, value, color)
    imgui.TextColored(getTheme().colors.muted, label)
    imgui.NextColumn()
    imgui.TextColored(color, value)
    imgui.NextColumn()
end

local hudFrame = imgui.OnFrame(
    function() return isHudVisible() end,
    function()
        local car = currentCar.handle
        if not car or not doesVehicleExist(car) then return end

        local sw, sh = getScreenResolution()
        local colors = getTheme().colors
        local h = cfg.settings.hud

        if h.pos_x and h.pos_y then
            imgui.SetNextWindowPos(imgui.ImVec2(h.pos_x, h.pos_y), imgui.Cond.Always, imgui.ImVec2(0.0, 0.0))
        else
            imgui.SetNextWindowPos(imgui.ImVec2(sw - HUD.RIGHT_MARGIN, sh / 2), imgui.Cond.Always, imgui.ImVec2(1.0, 0.5))
        end
        imgui.SetNextWindowSizeConstraints(imgui.ImVec2(HUD.WIDTH, 0), imgui.ImVec2(HUD.WIDTH, 1000))

        local flags = imgui.WindowFlags.NoDecoration
            + imgui.WindowFlags.NoInputs
            + imgui.WindowFlags.NoFocusOnAppearing
            + imgui.WindowFlags.NoBringToFrontOnFocus
            + imgui.WindowFlags.AlwaysAutoResize

        imgui.PushStyleVarFloat(imgui.StyleVar.WindowRounding, 8.0)
        imgui.PushStyleVarFloat(imgui.StyleVar.WindowBorderSize, 1.0)
        imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, HUD.PADDING)
        imgui.PushStyleVarVec2(imgui.StyleVar.ItemSpacing, imgui.ImVec2(10, 10))
        imgui.PushStyleColor(imgui.Col.WindowBg, imgui.ImVec4(colors.background.x, colors.background.y, colors.background.z, 0.72))
        imgui.PushStyleColor(imgui.Col.Border, imgui.ImVec4(colors.accent.x, colors.accent.y, colors.accent.z, 0.45))

        if imgui.Begin("##realistic_drift_hud", nil, flags) then
            local hp = currentCar.hp
            local hpRatio = clamp(hp / 1000, 0, 1)
            local hpColor = hpRatio < 0.4 and colors.danger or hpRatio < 0.7 and colors.warn or colors.accent_hi

            local speed = round(getCarSpeed(car) * 2)
            local gearValue = getCarCurrentGear(car)
            local gear = gearValue <= 0 and "R" or tostring(gearValue)
            local engineOn = isCarEngineOn(car)
            local driftOn = DRIFT.enabled
            local dmgOff = cfg.tuning.visual_damage_disabled

            local speedColor = colors.foreground
            if currentCar.cruise_active then
                speedColor = colors.accent_hi
            elseif currentCar.cruise_pending then
                speedColor = colors.warn
            end

            imgui.PushFont(fonts.sm)

            imgui.Columns(2, "##hud_rows", false)
            imgui.SetColumnWidth(0, HUD.LABEL_WIDTH)

            local driftSupported = currentCar.stock_profile ~= nil

            if h.drift then
                if driftSupported then
                    drawHudRow("DRIFT", driftOn and "ON" or "OFF", driftOn and colors.accent_hi or colors.warn)
                else
                    drawHudRow("DRIFT", "N/A", colors.danger)
                end
            end
            if h.engine then drawHudRow("ENGINE", engineOn and "ON" or "OFF", engineOn and colors.accent_hi or colors.warn) end
            if h.speed then drawHudRow("SPEED", string.format("%d KM/H", speed), speedColor) end
            if h.gear then drawHudRow("GEAR", gear, colors.foreground) end
            if h.strobes then
                if STROBES.enabled then
                    drawHudRow("STROBES", tostring(cfg.tuning.strobe_mode), colors.foreground)
                else
                    drawHudRow("STROBES", "OFF", colors.warn)
                end
            end
            if h.neon then
                if driftSupported then
                    local neonOn = hasNeons()
                    drawHudRow("NEON", neonOn and tostring(cfg.tuning.neon.mode) or "OFF", neonOn and colors.foreground or colors.warn)
                else
                    drawHudRow("NEON", "N/A", colors.danger)
                end
            end
            if h.hp then drawHudRow("HP", tostring(round(hp)), hpColor) end
            if h.no_dmg then drawHudRow("NO DMG", dmgOff and "ON" or "OFF", dmgOff and colors.accent_hi or colors.warn) end
            imgui.Columns(1)

            imgui.PopFont()
        end
        imgui.End()

        imgui.PopStyleColor(2)
        imgui.PopStyleVar(4)
    end
)

hudFrame.HideCursor = true

imgui.OnInitialize(function()
    local io = imgui.GetIO()
    io.IniFilename = nil

    local ranges = io.Fonts:GetGlyphRangesCyrillic()
    local fdir = getWorkingDirectory() .. "\\resource\\fonts\\"
    io.FontDefault = io.Fonts:AddFontFromFileTTF(fdir .. "Exo2-SemiBold.ttf", 16, nil, ranges)

    fonts.sm = io.Fonts:AddFontFromFileTTF(fdir .. "Exo2-SemiBold.ttf", 15, nil, ranges)
    fonts.lg = io.Fonts:AddFontFromFileTTF(fdir .. "Exo2-SemiBold.ttf", 18, nil, ranges)

    applyTheme(getTheme())
end)

ffi.cdef[[ short __stdcall GetKeyState(int nVirtKey); ]]

function releaseStuckMouseButtons()
    local io = imgui.GetIO()
    local buttons = { keys.VK_LBUTTON, keys.VK_RBUTTON, keys.VK_MBUTTON }

    for i, vk in ipairs(buttons) do
        if io.MouseDown[i - 1] and ffi.C.GetKeyState(vk) >= 0 then
            io.MouseDown[i - 1] = false
        end
    end
end

local mainFrame = imgui.OnFrame(
    function() return window[0] end,
    releaseStuckMouseButtons,
    function()
        local sw, sh = getScreenResolution()

        imgui.SetNextWindowPos(imgui.ImVec2(sw / 2, sh / 2), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
        imgui.SetNextWindowSize(imgui.ImVec2(460, 640), imgui.Cond.FirstUseEver)

        local themeColors = getTheme().colors
        imgui.PushStyleColor(imgui.Col.WindowBg, themeColors.background)
        imgui.PushStyleColor(imgui.Col.Border, themeColors.window_border)

        imgui.Begin("Realistic Drift (" .. version .. ")", window, imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoScrollbar)
        imgui.PopStyleColor(2)

        if imgui.BeginTabBar("##main_tabs") then
            if imgui.BeginTabItem("Главная") then
                components.Section("ТРАНСПОРТ")
                components.VehicleCard()

                imgui.Spacing()

                components.Section("ДРИФТ")
                components.DriftCard()

                imgui.Spacing()

                components.Section("ИНФОРМАЦИЯ")
                components.DriftCarsList()
                components.AboutCard()

                imgui.Spacing()

                components.Section("СООБЩЕСТВО")
                components.CommunityCard()

                imgui.EndTabItem()
            end

            if imgui.BeginTabItem("Тюнинг") then
                components.Section("НЕОНЫ")
                components.NeonsCard()

                imgui.Spacing()

                components.Section("КУЗОВ")
                components.BodyPartsCard()

                imgui.Spacing()

                components.Section("КОЛЁСА")
                components.WheelsCard()

                imgui.Spacing()

                components.Section("ФАРЫ")
                components.HeadlightsCard()

                imgui.EndTabItem()
            end

            if imgui.BeginTabItem("Настройки") then
                components.Section("HUD")
                components.HudSettingsCard()

                imgui.Spacing()

                components.Section("КАМЕРА")
                components.CameraCard()

                imgui.Spacing()

                components.Section("ХОТКЕИ")
                components.KeysCard()

                imgui.Spacing()

                components.Section("ИНТЕРФЕЙС")
                components.InterfaceCard()

                imgui.EndTabItem()
            end

            imgui.EndTabBar()
        end

        imgui.End()
    end
)

function main()
    while not isSampfuncsLoaded() or not isSampLoaded() do wait(100) end
    while not isSampAvailable() or not isOpcodesAvailable() do wait(100) end

    setVisualDamageDisabled(cfg.tuning.visual_damage_disabled)
    applyHeadlightColor()

    if installCamber() then
        applyCamber()
    else
        print("Camber patch skipped: unexpected bytes")
    end

    sampRegisterChatCommand("df", function()
        window[0] = not window[0]
        if not window[0] then keyListening = nil end
    end)

    while true do
        wait(0)

        local car = isCharInAnyCar(PLAYER_PED) and storeCarCharIsInNoSave(PLAYER_PED) or nil

        if currentCar.handle ~= car then
            stopCruise()
            disableDriftMode()

            if car then
                local model = getCarModel(car)
                local carCfg = CARS[model]
                local handlingId = getVehicleHandlingId(model)

                currentCar = {
                    handle = car,
                    model = model,
                    name = getNameOfVehicleModel(model),
                    handling_id = handlingId,
                    handling_base = HANDLING.BASE + handlingId * HANDLING.STRIDE,
                    stock_profile = carCfg and carCfg.stock_profile,
                    drift_profile = carCfg and carCfg.drift_profile,
                    is_automobile = not (isCharInAnyBoat(PLAYER_PED) or isCharInAnyHeli(PLAYER_PED)
                        or isCharInAnyPlane(PLAYER_PED) or isCharOnAnyBike(PLAYER_PED)),
                    cruise_active = false,
                    cruise_pending = false,
                    cruise_target_speed = 0.0,
                }

                applyWheelWidth()
            else
                currentCar = {}
            end
        end

        if car then
            currentCar.hp = getCarHealth(car)
            currentCar.primary_color, currentCar.secondary_color = getCarColours(car)
            currentCar.max_speed = round(mem.getfloat(currentCar.handling_base + HANDLING.OFF.MAX_VELOCITY, false) * 100)
            currentCar.drive_type = string.char(mem.getuint8(currentCar.handling_base + HANDLING.OFF.DRIVE_TYPE, false))
            currentCar.is_driver = getDriverOfCar(car) == PLAYER_PED
        end

        if isKeyJustPressed(cfg.keys.drift_toggle.value) then
            toggleDriftMode()
        end

        updateNeon()
        updateStrobes()
        applyFov()
        applyCameraHeight()

        if car then
            if currentCar.is_driver and not isCharInFlyingVehicle(PLAYER_PED) then
                handleCruiseKey()
                startCruiseIfPending()
                updateCruiseControl()
            else
                stopCruise()
            end
        end

        if STEER.enabled then
            if isCharDead(PLAYER_PED) then
                setCounterSteerEnabled(false)
            else
                updateSteering()
            end
        end

        if hudMoving and not isHudVisible() then
            hudMoving = false
        end

        local cameraControl = window[0] and not keyListening and isKeyDown(keys.VK_SPACE)
        mainFrame.HideCursor = cameraControl
        imgui.DisableInput = cameraControl
        if cameraControl then
            imgui.GetIO().KeysDown[keys.VK_SPACE] = false
        end

        hudFrame.HideCursor = not hudMoving
        if hudMoving then
            local x, y = getCursorPos()
            cfg.settings.hud.pos_x = x
            cfg.settings.hud.pos_y = y
            if hudMoving == "pending" then
                if not isKeyDown(1) then hudMoving = true end
            elseif isKeyJustPressed(1) then
                hudMoving = false
                saveConfig(cfg)
            end
        end

        updateKeyListening()
    end
end

function onScriptTerminate(script, quitGame)
    if script == thisScript() then
        resetFov()
        setCameraHeight(0)
        mainFrame.HideCursor = false
        imgui.DisableInput = false
        patchTurning(false)
        setExtraAirResistanceDisabled(false)
        setNitroDisabled(false)
        setVisualDamageDisabled(false)
        uninstallCamber()
        stopNeonMode()
        stopStrobeMode()

        if currentCar.cruise_active then
            removeStuckCarCheck(currentCar.handle)
        end
        mem.setint16(CRUISE.PAD_POINTER + CRUISE.BUTTON_SQUARE_OFFSET, 0, false)
        mem.setint16(CRUISE.PAD_POINTER + CRUISE.BUTTON_CROSS_OFFSET, 0, false)

        for base, saved in pairs(HANDLING.stock) do
            restoreStockHandling(base, saved)
        end

        if DRIFT.enabled then
            local car = currentCar.handle
            if car and doesVehicleExist(car) then
                setHydraulicsDisabled(car, false)
                updateCarPhysics(car, currentCar.stock_profile, currentCar.handling_base)
                clampCurrentGear(car, getHandlingNumGears(currentCar.handling_base))
            end
        end

        if HANDLING.scratch then
            freeMemory(HANDLING.scratch)
        end
    end
end

function onWindowMessage(m, p)
    if m == 0x0100 and p == keys.VK_ESCAPE and window[0] then
        consumeWindowMessage()
        if keyListening then
            keyListening = nil
        else
            window[0] = false
        end
    end
end