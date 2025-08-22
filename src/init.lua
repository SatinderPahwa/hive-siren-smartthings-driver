-- Hive Siren SmartThings Edge Driver
-- PRD-Compliant Version with Corrected Syntax

local capabilities = require "st.capabilities"
local ZigbeeDriver = require "st.zigbee"
local clusters = require "st.zigbee.zcl.clusters"
local defaults = require "st.zigbee.defaults"
local log = require "log"

-- Import clusters using recommended approach
local IASWD = clusters.IASWD
local IASZone = clusters.IASZone
local OnOff = clusters.OnOff
local Level = clusters.Level
local PowerConfiguration = clusters.PowerConfiguration
local Basic = clusters.Basic

-- Manufacturer specific constants from PRD
local MFG_CODE = 0x1168  -- Manufacturer code for LDS/Hive
local SOUNDER_STATE_ATTR = 0x4028  -- Manufacturer-specific sounder state attribute

-- PRD-specified endpoints
local SIREN_ENDPOINT = 0x01  -- EP 0x01: IAS Warning Device (0x0403)
local LIGHT_ENDPOINT = 0x02  -- EP 0x02: Dimmable Light (0x0101)

-- IAS WD Constants (PRD-Compliant)
local WARNING_MODE_STOP = 0x00
local WARNING_MODE_BURGLAR = 0x01
local WARNING_MODE_FIRE = 0x02
local WARNING_MODE_EMERGENCY = 0x03
local WARNING_MODE_POLICE_PANIC = 0x04
local WARNING_MODE_FIRE_PANIC = 0x05
local WARNING_MODE_EMERGENCY_PANIC = 0x06
local STROBE_NO = 0
local STROBE_YES = 1
local SIREN_LEVEL_LOW = 0
local SIREN_LEVEL_MEDIUM = 1
local SIREN_LEVEL_HIGH = 2
local SIREN_LEVEL_VERY_HIGH = 3
local DEFAULT_WARNING_DURATION = 60  -- Fallback if MaxDuration not available
local siren_timer = nil  -- Timer for tracking siren state

---
-- CAPABILITY HANDLERS
---

local function handle_alarm(driver, device, command)
  log.info(string.format("ALARM HANDLER: Received command: %s", command.command))
  
  -- Cancel any existing timer
  if siren_timer then
    device.thread:cancel_timer(siren_timer)
    siren_timer = nil
  end
  
  local warning_mode = WARNING_MODE_BURGLAR
  local strobe = STROBE_NO
  local siren_level = SIREN_LEVEL_HIGH
  
  -- Get device's MaxDuration or use default
  local max_duration = device:get_field("max_duration") or DEFAULT_WARNING_DURATION
  local duration = max_duration  -- Use max duration for all active warnings

  if command.command == "off" then
    -- Send explicit stop command
    warning_mode = WARNING_MODE_STOP
    siren_level = SIREN_LEVEL_LOW
    duration = 0
    strobe = STROBE_NO
    log.info("Sending STOP command to turn off siren")
  elseif command.command == "siren" then
    -- Siren only - use EMERGENCY mode for strong activation
    warning_mode = WARNING_MODE_EMERGENCY
    strobe = STROBE_NO
    siren_level = SIREN_LEVEL_HIGH
  elseif command.command == "strobe" then
    -- Strobe only - use EMERGENCY mode with strobe enabled but low siren
    warning_mode = WARNING_MODE_EMERGENCY
    strobe = STROBE_YES
    siren_level = SIREN_LEVEL_LOW  -- Keep siren quiet but mode active
  elseif command.command == "both" then
    -- Both siren and strobe - use BURGLAR mode
    warning_mode = WARNING_MODE_BURGLAR
    strobe = STROBE_YES
    siren_level = SIREN_LEVEL_HIGH
  end

  -- Build IASWD command parameters according to PRD specifications
  local warning_info = (warning_mode & 0x0F) | ((strobe & 0x03) << 4) | ((siren_level & 0x03) << 6)
  local strobe_duty_cycle = (strobe == STROBE_YES) and 50 or 0
  local strobe_level = (strobe == STROBE_YES) and SIREN_LEVEL_HIGH or 0
  
  log.info(string.format("PRD-Compliant StartWarning: mode=0x%02X, duration=%d sec, strobe_duty=%d, strobe_level=%d", 
    warning_info, duration, strobe_duty_cycle, strobe_level))
  
  -- Send command to siren endpoint
  device:send(IASWD.server.commands.StartWarning(device, warning_info, duration, strobe_duty_cycle, strobe_level):to_endpoint(SIREN_ENDPOINT))
  
  -- Set timer for automatic status update when siren should stop (only for non-stop commands)
  if command.command ~= "off" and duration > 0 then
    siren_timer = device.thread:call_with_delay(duration, function()
      log.info("Siren auto-stop timer expired after " .. duration .. " seconds")
      device:emit_component_event(
        device.profile.components.main, 
        capabilities.alarm.alarm("off")
      )
      siren_timer = nil
    end)
  end
  
  -- Read sounder state after sending command (manufacturer-specific attribute)
  device.thread:call_with_delay(1, function()
    log.info("Reading manufacturer-specific sounder state attribute")
    -- Using raw read for manufacturer-specific attribute
    local data_types = require "st.zigbee.data_types"
    local read_attribute = require "st.zigbee.zcl.global_commands.read_attribute"
    local read_body = read_attribute.ReadAttribute({
      read_attribute.ReadAttributeAttributeRecord(SOUNDER_STATE_ATTR, data_types.Uint8.ID)
    })
    
    local zclh = require "st.zigbee.zcl.frame"
    local zcl_frame = zclh.ZCLFrame({
      hdr = zclh.ZCLHeader({
        cmd = data_types.ZCLCommandId(read_attribute.ReadAttribute.ID),
        mfg_code = data_types.validate_or_build_type(MFG_CODE, data_types.Uint16, "mfg_code")
      }),
      body = read_body
    })
    
    device:send(zcl_frame:to_endpoint(SIREN_ENDPOINT))
  end)
  
  device:emit_component_event(
    device.profile.components.main, 
    capabilities.alarm.alarm(command.command)
  )
end

local function handle_switch(driver, device, command)
  log.info(string.format("SWITCH HANDLER: Received command: %s for component: %s", 
    command.command, command.component))
  
  local zigbee_command = (command.command == "on") and 
    OnOff.server.commands.On(device) or OnOff.server.commands.Off(device)
  
  -- Send command and verify with read
  device:send(zigbee_command:to_endpoint(LIGHT_ENDPOINT))
  
  -- Schedule a read to verify the command was received
  device.thread:call_with_delay(1, function()
    device:send(OnOff.attributes.OnOff:read(device):to_endpoint(LIGHT_ENDPOINT))
  end)
  
  -- Emit event for the correct component
  local component = command.component and device.profile.components[command.component] or device.profile.components.light
  device:emit_component_event(
    component, 
    capabilities.switch.switch(command.command)
  )
end

local function handle_level(driver, device, command)
  local level = command.args.level
  log.info(string.format("LEVEL HANDLER: Set level to %d%% for component: %s", 
    level, command.component))
  
  -- Convert percentage (0-100) to Zigbee level (0-254)
  local zigbee_level = math.floor(level * 2.54)
  
  -- Send level command with transition time of 1 second
  device:send(Level.server.commands.MoveToLevelWithOnOff(device, zigbee_level, 10):to_endpoint(LIGHT_ENDPOINT))
  
  -- Schedule a read to verify the command was received
  device.thread:call_with_delay(2, function()
    device:send(Level.attributes.CurrentLevel:read(device):to_endpoint(LIGHT_ENDPOINT))
  end)
  
  -- Emit event for the correct component
  local component = command.component and device.profile.components[command.component] or device.profile.components.light
  device:emit_component_event(
    component, 
    capabilities.switchLevel.level(level)
  )
end

---
-- LIFECYCLE HANDLERS
---

local function device_added(driver, device)
  log.info("Hive Siren added: " .. device.id)
  
  -- Initialize device state for both components
  device:emit_component_event(device.profile.components.main, capabilities.alarm.alarm("off"))
  device:emit_component_event(device.profile.components.main, capabilities.battery.battery(100))
  
  if device.profile.components.light then
    device:emit_component_event(device.profile.components.light, capabilities.switch.switch("off"))
    device:emit_component_event(device.profile.components.light, capabilities.switchLevel.level(100))
  end
  
  -- Read basic device info
  device:send(Basic.attributes.ManufacturerName:read(device):to_endpoint(SIREN_ENDPOINT))
  device:send(Basic.attributes.ModelIdentifier:read(device):to_endpoint(SIREN_ENDPOINT))
end

local function device_init(driver, device)
  log.info("Hive Siren initialized: " .. device.id)
  
  -- Perform IAS Zone enrollment sequence
  log.info("Starting IAS Zone enrollment")
  
  -- First read the zone type and status
  device:send(IASZone.attributes.ZoneType:read(device):to_endpoint(SIREN_ENDPOINT))
  device:send(IASZone.attributes.ZoneStatus:read(device):to_endpoint(SIREN_ENDPOINT))
  
  -- Get hub EUI from driver environment
  local hub_zigbee_eui = (driver.environment_info and driver.environment_info.hub_zigbee_eui) or nil
  
  if not hub_zigbee_eui then
    -- Wait for driver startup state to be available
    log.info("Hub EUI not immediately available, will retry after startup")
    device.thread:call_with_delay(5, function()
      local delayed_hub_eui = (driver.environment_info and driver.environment_info.hub_zigbee_eui) or nil
      if delayed_hub_eui then
        log.info("Delayed CIE address write: " .. tostring(delayed_hub_eui))
        device:send(IASZone.attributes.IASCIEAddress:write(device, delayed_hub_eui):to_endpoint(SIREN_ENDPOINT))
        
        -- Send enrollment response after CIE address write
        device.thread:call_with_delay(2, function()
          log.info("Sending delayed Zone Enroll Response")
          device:send(IASZone.server.commands.ZoneEnrollResponse(device, 0x00, 0x01):to_endpoint(SIREN_ENDPOINT))
        end)
      else
        log.error("Hub EUI still not available - siren functionality will be limited")
      end
    end)
  end
  
  if hub_zigbee_eui then
    log.info("Writing CIE address: " .. tostring(hub_zigbee_eui))
    device:send(IASZone.attributes.IASCIEAddress:write(device, hub_zigbee_eui):to_endpoint(SIREN_ENDPOINT))
    
    -- Trigger enrollment after setting CIE address
    device.thread:call_with_delay(2, function()
      log.info("Sending Zone Enroll Request")
      -- Send zone enroll response to complete enrollment
      device:send(IASZone.server.commands.ZoneEnrollResponse(device, 0x00, 0x01):to_endpoint(SIREN_ENDPOINT))
    end)
  else
    log.warn("Hub EUI not available for IAS Zone enrollment - device may not function properly")
  end
  
  -- Schedule periodic refresh to keep device alive
  device.thread:call_on_schedule(
    300,  -- Every 5 minutes
    function()
      log.debug("Sending keep-alive refresh")
      -- Read light state to maintain connection
      device:send(OnOff.attributes.OnOff:read(device):to_endpoint(LIGHT_ENDPOINT))
    end,
    "keep_alive_timer"
  )
end

local function do_configure(driver, device)
  log.info("Configuring Hive Siren: " .. device.id)
  
  -- Configure cluster reporting per PRD specifications
  device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:configure_reporting(device, 30, 21600, 1):to_endpoint(SIREN_ENDPOINT))
  device:send(OnOff.attributes.OnOff:configure_reporting(device, 0, 300, 1):to_endpoint(LIGHT_ENDPOINT))
  device:send(Level.attributes.CurrentLevel:configure_reporting(device, 1, 3600, 1):to_endpoint(LIGHT_ENDPOINT))
  
  -- Read MaxDuration from IASWD cluster (PRD shows this is critical)
  device:send(IASWD.attributes.MaxDuration:read(device):to_endpoint(SIREN_ENDPOINT))
  
  -- Read initial states
  device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:read(device):to_endpoint(SIREN_ENDPOINT))
  device:send(OnOff.attributes.OnOff:read(device):to_endpoint(LIGHT_ENDPOINT))
  device:send(Level.attributes.CurrentLevel:read(device):to_endpoint(LIGHT_ENDPOINT))
end

-- IAS Zone enrollment request handler
local function ias_zone_enroll_request_handler(driver, device, zone_type, manufacturer)
  log.info(string.format("IAS Zone enrollment request received - Zone Type: %s, Manufacturer: %s", 
    tostring(zone_type), tostring(manufacturer)))
  
  -- Send enrollment response with success status
  device:send(IASZone.server.commands.ZoneEnrollResponse(device, 0x00, 0x01):to_endpoint(SIREN_ENDPOINT))
  log.info("Sent IAS Zone enrollment response")
end

-- IAS Zone status change handler
local function ias_zone_status_change_handler(driver, device, zone_status)
  log.info(string.format("IAS Zone status change: 0x%04X", zone_status.value))
  
  -- Update device status based on zone status bits
  local is_alarm1 = (zone_status.value & 0x0001) ~= 0
  local is_alarm2 = (zone_status.value & 0x0002) ~= 0
  local is_tamper = (zone_status.value & 0x0004) ~= 0
  local is_battery_low = (zone_status.value & 0x0008) ~= 0
  
  if is_battery_low then
    device:emit_component_event(device.profile.components.main, 
      capabilities.battery.battery(10))  -- Low battery warning
  end
end

-- Battery reporting handler
local function battery_percent_handler(driver, device, value)
  if value and value.value then
    -- Clamp battery percentage to valid range (0-100)
    local battery_percent = math.max(0, math.min(100, value.value))
    log.info(string.format("Battery level: %d%% (raw: %d)", battery_percent, value.value))
    device:emit_component_event(device.profile.components.main, 
      capabilities.battery.battery(battery_percent))
  end
end

-- OnOff attribute handler for light endpoint
local function onoff_attr_handler(driver, device, value, zb_rx)
  if zb_rx.address_header.src_endpoint.value == LIGHT_ENDPOINT then
    log.info(string.format("Light OnOff state: %s", value.value and "on" or "off"))
    device:emit_component_event(
      device.profile.components.light,
      capabilities.switch.switch(value.value and "on" or "off")
    )
  end
end

-- Level attribute handler for light endpoint  
local function level_attr_handler(driver, device, value, zb_rx)
  if zb_rx.address_header.src_endpoint.value == LIGHT_ENDPOINT then
    local level_percent = math.floor(value.value / 2.54)
    log.info(string.format("Light level: %d%%", level_percent))
    device:emit_component_event(
      device.profile.components.light,
      capabilities.switchLevel.level(level_percent)
    )
  end
end

-- MaxDuration attribute handler
local function max_duration_handler(driver, device, value, zb_rx)
  if value and value.value then
    log.info(string.format("Device MaxDuration: %d seconds (%d minutes)", value.value, math.floor(value.value/60)))
    device:set_field("max_duration", value.value)
  end
end

-- Manufacturer-specific sounder state handler
local function sounder_state_handler(driver, device, value, zb_rx)
  if value and value.value ~= nil then
    local is_sounding = value.value == 1
    log.info(string.format("Sounder state (0x4028): %s (value=0x%02X)", 
      is_sounding and "SOUNDING" or "SILENT", value.value))
    
    -- Update alarm status based on sounder state
    if not is_sounding then
      -- Siren has stopped
      if siren_timer then
        device.thread:cancel_timer(siren_timer)
        siren_timer = nil
      end
      device:emit_component_event(
        device.profile.components.main, 
        capabilities.alarm.alarm("off")
      )
    end
  end
end

---
-- DRIVER DEFINITION
---

local hive_siren_driver = {
  supported_capabilities = {
    capabilities.alarm,
    capabilities.switch,
    capabilities.switchLevel,
    capabilities.battery,
    capabilities.refresh
  },
  
  capability_handlers = {
    [capabilities.alarm.ID] = {
      [capabilities.alarm.commands.off.NAME] = handle_alarm,
      [capabilities.alarm.commands.siren.NAME] = handle_alarm,
      [capabilities.alarm.commands.strobe.NAME] = handle_alarm,
      [capabilities.alarm.commands.both.NAME] = handle_alarm
    },
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_switch,
      [capabilities.switch.commands.off.NAME] = handle_switch
    },
    [capabilities.switchLevel.ID] = {
      [capabilities.switchLevel.commands.setLevel.NAME] = handle_level
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = function(driver, device)
        device:send(IASWD.attributes.MaxDuration:read(device):to_endpoint(SIREN_ENDPOINT))
        device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:read(device):to_endpoint(SIREN_ENDPOINT))
        device:send(OnOff.attributes.OnOff:read(device):to_endpoint(LIGHT_ENDPOINT))
        device:send(Level.attributes.CurrentLevel:read(device):to_endpoint(LIGHT_ENDPOINT))
      end
    }
  },
  
  zigbee_handlers = {
    cluster = {
      [IASZone.ID] = {
        [IASZone.client.commands.ZoneStatusChangeNotification.ID] = ias_zone_status_change_handler,
        [IASZone.client.commands.ZoneEnrollRequest.ID] = ias_zone_enroll_request_handler
      }
    },
    attr = {
      [PowerConfiguration.ID] = {
        [PowerConfiguration.attributes.BatteryPercentageRemaining.ID] = battery_percent_handler
      },
      [OnOff.ID] = {
        [OnOff.attributes.OnOff.ID] = onoff_attr_handler
      },
      [Level.ID] = {
        [Level.attributes.CurrentLevel.ID] = level_attr_handler
      },
      [IASWD.ID] = {
        [IASWD.attributes.MaxDuration.ID] = max_duration_handler,
        -- Manufacturer-specific sounder state (0x4028) handled separately
      }
    }
  },
  
  lifecycle_handlers = {
    added = device_added,
    init = device_init,
    doConfigure = do_configure
  }
}

-- Register default handlers
defaults.register_for_default_handlers(hive_siren_driver, hive_siren_driver.supported_capabilities)

-- Create and run driver
local driver = ZigbeeDriver("hive-siren", hive_siren_driver)
driver:run()