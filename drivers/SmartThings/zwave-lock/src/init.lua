-- Copyright 2026 SmartThings, Inc.
-- Licensed under the Apache License, Version 2.0

--- @type st.zwave.Driver
local ZwaveDriver = require "st.zwave.driver"
--- @type st.zwave.defaults
local defaults = require "st.zwave.defaults"
--- @type st.zwave.CommandClass
local cc = require "st.zwave.CommandClass"
--- @type st.zwave.CommandClass.UserCode
local UserCode = (require "st.zwave.CommandClass.UserCode")({ version = 1 })
--- @type st.zwave.CommandClass.Notification
local Notification = (require "st.zwave.CommandClass.Notification")({version=3})
--- @type st.zwave.CommandClass.DoorLock
local DoorLock = (require "st.zwave.CommandClass.DoorLock")({ version = 1 })

local capabilities = require "st.capabilities"

local consts              = require "lock_utils.constants"
local lock_utils          = require "lock_utils.utils"
local table_utils         = require "lock_utils.tables"
local zwave_handlers      = require "lock_handlers.zwave_responses"
local bp_package_variant  = require "bp_package_variant"
local capability_handlers = require "lock_handlers.capabilities"
local LockDefaults = require "st.zwave.defaults.lock"
local default_lock = LockDefaults.capability_handlers[capabilities.lock.commands.lock]
local default_unlock = LockDefaults.capability_handlers[capabilities.lock.commands.unlock]
local default_door_lock_operation_report =
  LockDefaults.zwave_handlers[cc.DOOR_LOCK][DoorLock.OPERATION_REPORT]

local BP_MIGRATION_TEST_ID = "heartsample19211.bpMigrationTest"
local BP_LOCK_ACTIVITY_ID = "heartsample19211.lockActivity"
local PENDING_REMOTE_ACTIVITY = "bp_pending_remote_activity"
local PENDING_REMOTE_ACTIVITY_TOKEN = "bp_pending_remote_activity_token"
local REMOTE_ACTIVITY_TIMEOUT_SECONDS = 20
local json = require "dkjson"

local LockLifecycle = {}

local function copy_legacy_codes_to_migrated_tables(device)
  local encoded = device:get_latest_state(
    "main",
    capabilities.lockCodes.ID,
    capabilities.lockCodes.lockCodes.NAME
  )

  local lock_codes
  if type(encoded) == "table" then
    lock_codes = encoded
  elseif type(encoded) == "string" and encoded ~= "" then
    local ok, decoded = pcall(json.decode, encoded)
    if ok and type(decoded) == "table" then
      lock_codes = decoded
    end
  end

  if type(lock_codes) ~= "table" then
    device.log.warn("BP migration test: no legacy lockCodes data to copy")
    return false
  end

  local slots = {}
  for raw_slot, name in pairs(lock_codes) do
    local slot = tonumber(raw_slot)
    if slot and slot > 0 and slot == math.floor(slot) and
        type(name) == "string" and name ~= "" then
      table.insert(slots, { slot = slot, name = name })
    end
  end

  table.sort(slots, function(a, b) return a.slot < b.slot end)

  for _, item in ipairs(slots) do
    local credential_name = string.format("%s PIN", item.name)

    local user = table_utils.find_entry(device, "users", item.slot)
    if user then
      table_utils.update_entry(device, "users", item.slot, {
        userName = item.name,
      })
    else
      table_utils.add_entry(device, "users", {
        userIndex = item.slot,
        userName = item.name,
        userType = "adminMember",
      })
    end

    local credential = table_utils.find_entry(device, "credentials", item.slot)
    if credential then
      table_utils.update_entry(device, "credentials", item.slot, {
        credentialName = credential_name,
        credentialType = "pin",
        userIndex = item.slot,
      })
    else
      table_utils.add_entry(device, "credentials", {
        credentialIndex = item.slot,
        credentialName = credential_name,
        credentialType = "pin",
        userIndex = item.slot,
      })
    end
  end

  device.log.info(string.format(
    "BP migration test: copied %d legacy lock-code entries", #slots
  ))
  return true
end

local function emit_bp_migration_state(device, migrated)
  if device:supports_capability_by_id(BP_MIGRATION_TEST_ID, "main") then
    local bp_migration_test = capabilities[BP_MIGRATION_TEST_ID]
    device:emit_event(bp_migration_test.mode(
      migrated and "migrated" or "legacy",
      { visibility = { displayed = false } }
    ))
  end

  if device:supports_capability(capabilities.lockCodes) then
    device:emit_event(capabilities.lockCodes.migrated(
      migrated,
      { visibility = { displayed = false } }
    ))
  end
end

local function set_bp_migration_state(driver, device, migrated)
  if migrated and not copy_legacy_codes_to_migrated_tables(device) then
    return false
  end

  device:set_field(consts.DRIVER_STATE.SLGA_MIGRATED, migrated, { persist = true })
  emit_bp_migration_state(device, migrated)
  return true
end

function LockLifecycle.device_added(driver, device)
  if device:supports_capability(capabilities.lockCodes) and device._provisioning_state == "TYPED" then
    -- set the migrated field to true so new devices use lockCredentials/lockUsers from the start.
    -- auto-migration is only run for typed devices, as provisioned devices have already been onboarded,
    -- and should be migrated manually by the user.
    device:emit_event(capabilities.lockCodes.migrated(true, { visibility = { displayed = false } }))
    device:set_field(consts.DRIVER_STATE.SLGA_MIGRATED, true, { persist = true })
  end
  if device:supports_capability(capabilities.tamperAlert) then
    device:emit_event(capabilities.tamperAlert.tamper.clear())
  end
  -- set initial state
  driver:inject_capability_command(device, {
    capability = capabilities.refresh.ID,
    command = capabilities.refresh.commands.refresh.NAME,
    args = {}
  })
end

function LockLifecycle.init(driver, device)
  if not bp_package_variant.migrated_only then
    emit_bp_migration_state(
      device,
      device:get_field(consts.DRIVER_STATE.SLGA_MIGRATED) == true
    )
  end

  -- Restore users/credentials capability state from the persistent store in case
  -- the capability state cache was wiped since the last driver run.
  table_utils.restore_from_persistent_store(device)

  local lock_pins_supported_by_profile = device:supports_capability(capabilities.lockCodes)
  if lock_pins_supported_by_profile and device:get_field(consts.DRIVER_STATE.SLGA_MIGRATED) == true then
    -- ensure lockCodes capability state is reflected correctly for already migrated devices
    device:emit_event(capabilities.lockCodes.migrated(true, { visibility = { displayed = false } }))
    device:emit_event(capabilities.lockCredentials.supportedCredentials({ consts.CRED_TYPE_PIN }, { visibility = { displayed = false } }))
  end

  -- existing devices may predate the default PIN length being set
  lock_utils.ensure_pin_length_bounds(device)

  if device:supports_capability(capabilities.tamperAlert) then
    -- ensure our user/credential state is accurate to the current device state
    device:emit_event(capabilities.tamperAlert.tamper.clear())
  end

  -- ensure our user/credential state is accurate to the current device state.
  -- the delay allows the number of supported users to be read first.
  device.thread:call_with_delay(15, function() lock_utils.sync_device_state(device) end)
end

function LockLifecycle.driver_switched(driver, device)
  if device:get_latest_state("main", capabilities.lockCodes.ID, capabilities.lockCodes.migrated.NAME) == true then
    device:set_field(consts.DRIVER_STATE.SLGA_MIGRATED, true, { persist = true })
  end
  device:try_update_metadata({ provisioning_state = "PROVISIONED" })
end

local function refresh(driver, device, command)
  capability_handlers.refresh(driver, device, command)
end

local function test_migrate(driver, device, command)
  set_bp_migration_state(driver, device, true)
end

local function test_revert(driver, device, command)
  set_bp_migration_state(driver, device, false)
end


local function queue_remote_activity(device, expected_mode, activity, message)
  local activity_capability = capabilities[BP_LOCK_ACTIVITY_ID]
  if activity_capability == nil or not device:supports_capability(activity_capability) then
    return
  end

  local token = (device:get_field(PENDING_REMOTE_ACTIVITY_TOKEN) or 0) + 1
  device:set_field(PENDING_REMOTE_ACTIVITY_TOKEN, token)
  device:set_field(PENDING_REMOTE_ACTIVITY, {
    token = token,
    expected_mode = expected_mode,
    activity = activity,
    message = message,
  })

  device.thread:call_with_delay(REMOTE_ACTIVITY_TIMEOUT_SECONDS, function()
    local pending = device:get_field(PENDING_REMOTE_ACTIVITY)
    if pending and pending.token == token then
      device:set_field(PENDING_REMOTE_ACTIVITY, nil)
    end
  end)
end

local function bp_lock(driver, device, command)
  queue_remote_activity(
    device, DoorLock.door_lock_mode.DOOR_SECURED, "remoteLocked", "Locked remotely"
  )
  default_lock(driver, device, command)
end

local function bp_unlock(driver, device, command)
  queue_remote_activity(
    device, DoorLock.door_lock_mode.DOOR_UNSECURED, "remoteUnlocked", "Unlocked remotely"
  )
  default_unlock(driver, device, command)
end

local function bp_door_lock_operation_report(driver, device, cmd)
  default_door_lock_operation_report(driver, device, cmd)

  local pending = device:get_field(PENDING_REMOTE_ACTIVITY)
  if pending and cmd.args.door_lock_mode == pending.expected_mode then
    device:set_field(PENDING_REMOTE_ACTIVITY, nil)

    local features = require "legacy-handlers.schlage-lock.schlage-lock-bp.features"
    features.emit_activity(device, pending.activity, pending.message, "", 0)
  end
end

local driver_template = {
  lifecycle_handlers = {
    added = LockLifecycle.device_added,
    driver_switched = LockLifecycle.driver_switched,
    init = LockLifecycle.init,
  },
  zwave_handlers = {
    [cc.TIME] = {
      [0x01] = zwave_handlers.time_get_handler, -- used by DanaLock
      [0x03] = zwave_handlers.date_get_handler
    },
    [cc.DOOR_LOCK] = {
      [DoorLock.OPERATION_REPORT] = bp_door_lock_operation_report,
    },
    [cc.NOTIFICATION] = {
      [Notification.REPORT] = zwave_handlers.notification_report
    },
    [cc.USER_CODE] = {
      [UserCode.REPORT] = zwave_handlers.user_code_report,
      [UserCode.USERS_NUMBER_REPORT] = zwave_handlers.users_number_report,
    }
  },
  capability_handlers = {
    [capabilities.lock.ID] = {
      [capabilities.lock.commands.lock.NAME] = bp_lock,
      [capabilities.lock.commands.unlock.NAME] = bp_unlock,
    },
    [capabilities.lockUsers.ID] = {
      [capabilities.lockUsers.commands.addUser.NAME] = capability_handlers.add_user,
      [capabilities.lockUsers.commands.updateUser.NAME] = capability_handlers.update_user,
      [capabilities.lockUsers.commands.deleteUser.NAME] = capability_handlers.delete_user,
      [capabilities.lockUsers.commands.deleteAllUsers.NAME] = capability_handlers.delete_all_users,
    },
    [capabilities.lockCredentials.ID] = {
      [capabilities.lockCredentials.commands.addCredential.NAME] = capability_handlers.add_credential,
      [capabilities.lockCredentials.commands.updateCredential.NAME] = capability_handlers.update_credential,
      [capabilities.lockCredentials.commands.deleteCredential.NAME] = capability_handlers.delete_credential,
      [capabilities.lockCredentials.commands.deleteAllCredentials.NAME] = capability_handlers.delete_all_credentials,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = refresh,
    },
    [BP_MIGRATION_TEST_ID] = not bp_package_variant.migrated_only and {
      migrate = test_migrate,
      revert = test_revert,
    } or nil,
  },
  supported_capabilities = {
    capabilities.lock,
    capabilities.lockCodes,
    capabilities.lockUsers,
    capabilities.lockCredentials,
    capabilities.battery,
    capabilities.tamperAlert,
  },
  sub_drivers = require("sub_drivers"),
  shared_device_thread_enabled = true,
}

defaults.register_for_default_handlers(driver_template, driver_template.supported_capabilities)
local lock = ZwaveDriver("zwave_lock", driver_template)
lock:run()
