package com.example.veepoo_sdk

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.inuker.bluetooth.library.Code
import com.inuker.bluetooth.library.model.BleGattProfile
import com.veepoo.protocol.VPOperateManager
import com.veepoo.protocol.listener.base.*
import com.veepoo.protocol.listener.data.*
import com.veepoo.protocol.model.datas.*
import com.veepoo.protocol.model.settings.*
import com.veepoo.protocol.model.enums.*
import com.veepoo.protocol.util.VPLogger
import com.veepoo.protocol.util.FunctionCheckUtil
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import org.json.JSONObject
import android.util.Log

private const val TAG = "VeepooPlugin"

class VeepooSdkPlugin : FlutterPlugin, MethodCallHandler, EventChannel.StreamHandler {
    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var eventSink: EventChannel.EventSink? = null
    private lateinit var context: Context
    private val mainHandler = Handler(Looper.getMainLooper())
    private var currentMac: String? = null
    private var currentConnectStatusListener: IABleConnectStatusListener? = null
    private var isHeartDetecting = false
    private var isSpo2Detecting = false
    private var isBreathDetecting = false
    private var isBpDetecting = false
    private var isTempDetecting = false
    private var isHrvDetecting = false
    private var isStressDetecting = false
    private var heartRetryRunnable: Runnable? = null
    private var lastCustomSettingData: CustomSettingData? = null
    private var lastPwdWearDetectStatus: EFunctionStatus? = null

    // Per-phase sensor diagnostic counters (for concise summary & wear-error debugging)
    private var hrCallbacks = 0
    private var hrValidCount = 0
    private var hrWearErrorCount = 0
    private var hrBusyCount = 0
    private var hrRetries = 0
    private var hrLastStatus: EHeartStatus? = null
    private var hrLastValidValue = 0
    private var hrFirstValidLogged = false

    private var spo2Callbacks = 0
    private var spo2ValidCount = 0
    private var rrValidCount = 0
    private var spo2UnpassWearCount = 0
    private var spo2BusyCount = 0
    private var spo2LastSpState: ESPO2HStatus? = null
    private var spo2LastDevState: EDeviceStatus? = null
    private var spo2LastVal = 0
    private var rrLastVal = 0
    private var spo2FirstValidLogged = false
    private var rrFirstValidLogged = false

    private var breathCallbacks = 0
    private var breathValidCount = 0
    private var breathLastDevState: EDeviceStatus? = null
    private var breathLastVal = 0
    private var breathFirstValidLogged = false

    private var bpCallbacks = 0
    private var bpMaxProgress = 0
    private var bpLastStatus: EBPDetectStatus? = null
    private var bpLastHigh = 0
    private var bpLastLow = 0
    private var bpWearOffCount = 0
    private var bpBusyCount = 0
    private var bpChargingCount = 0
    private var bpLowBatCount = 0
    private var bpCompletedLogged = false

    private var tempCallbacks = 0
    private var tempMaxProgress = 0
    private var tempLastDevState = -1
    private var tempLastOprate = -1
    private var tempLastCore = 0f
    private var tempLastSkin = 0f
    private var tempFirstValidLogged = false

    private var hrvCallbacks = 0
    private var hrvLastVal = 0
    private var hrvFailState: HrvDetectState? = null
    private var hrvStopped = false

    private var stressCallbacks = 0
    private var stressMaxProgress = 0
    private var stressLastVal = 0
    private var stressFailState: PressureDetectState? = null
    private var stressStopped = false

    private fun bleStatusLabel(status: Int): String = when (status) {
        0 -> "DEV_DISCONNECTED"
        1 -> "DEV_CONNECTING"
        2 -> "DEV_CONNECTED"
        3 -> "DEV_DISCONNECTING"
        16 -> "STATUS_CONNECTED"
        19 -> "SERVICE_READY"
        32 -> "STATUS_DISCONNECTED"
        else -> "CODE_$status"
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        context = flutterPluginBinding.applicationContext
        VPLogger.setDebug(false) // Disable verbose internal Bluetooth logging spam
        VPOperateManager.getInstance().init(context) // Initialize SDK
        try {
            VPOperateManager.setShowFunctionNotSupportToast(false) // Suppress all "This feature is not supported" toasts
        } catch (_: Exception) {}
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, "veepoo_methods")
        channel.setMethodCallHandler(this)

        eventChannel = EventChannel(flutterPluginBinding.binaryMessenger, "veepoo_events")
        eventChannel.setStreamHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "connect" -> {
                val mac = call.argument<String>("mac") ?: return result.error("INVALID_ARG", "MAC required", null)
                currentMac = mac
                lastCustomSettingData = null
                lastPwdWearDetectStatus = null
                Log.i(TAG, "[connect] Connecting to MAC: $mac")
                
                // Ensure scanning is stopped prior to GATT connection to prevent status 133 errors
                try {
                    VPOperateManager.getInstance().stopScanDevice()
                } catch (e: Exception) {
                    Log.w(TAG, "[connect] Error stopping scan before connect: ${e.message}")
                }
                
                // Unregister any previous connect status listener to avoid duplicate callbacks
                currentConnectStatusListener?.let { listener ->
                    try {
                        VPOperateManager.getInstance().unregisterConnectStatusListener(mac, listener)
                    } catch (_: Exception) {}
                }

                // Register connection status listener immediately to avoid missing callbacks
                val listener = object : IABleConnectStatusListener() {
                    override fun onConnectStatusChanged(mac: String?, status: Int) {
                        Log.i(TAG, "[connectionState] mac=$mac status=$status (${bleStatusLabel(status)})")
                        sendEvent(JSONObject().apply {
                            put("type", "connectionState")
                            put("state", status)
                        })
                    }
                }
                currentConnectStatusListener = listener
                VPOperateManager.getInstance().registerConnectStatusListener(mac, listener)

                val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                VPOperateManager.getInstance().connectDevice(mac, { code, profile, isOadModel ->
                    Log.i(TAG, "[connect] connectDevice result code=$code")
                    if (isReplied.compareAndSet(false, true)) {
                        if (code == Code.REQUEST_SUCCESS) {
                            mainHandler.post { result.success(true) }
                        } else {
                            Log.e(TAG, "[connect] Connection FAILED with code=$code")
                            mainHandler.post { result.success(false) }
                        }
                    }
                }, { state ->
                    Log.i(TAG, "[connect] notifyState callback, state=$state")
                    sendEvent(JSONObject().apply {
                        put("type", "notifyState")
                        put("state", state)
                    })
                })
            }
            "startScan" -> {
                try {
                    VPOperateManager.getInstance().stopScanDevice()
                } catch (_: Exception) {}

                VPOperateManager.getInstance().startScanDevice(object : com.inuker.bluetooth.library.search.response.SearchResponse {
                    override fun onSearchStarted() {}
                    override fun onDeviceFounded(device: com.inuker.bluetooth.library.search.SearchResult?) {
                        if (device != null) {
                            val address = device.address ?: ""
                            if (address.isNotEmpty()) {
                                val name = when {
                                    !device.name.isNullOrEmpty() && device.name != "NULL" -> device.name
                                    device.device != null && !device.device.name.isNullOrEmpty() && device.device.name != "NULL" -> device.device.name
                                    else -> "Unknown Device"
                                }
                                sendEvent(JSONObject().apply {
                                    put("type", "scanResult")
                                    put("mac", address)
                                    put("name", name)
                                    })
                            }
                        }
                    }
                    override fun onSearchStopped() {}
                    override fun onSearchCanceled() {}
                })
                result.success(true)
            }
            "stopScan" -> {
                VPOperateManager.getInstance().stopScanDevice()
                result.success(true)
            }
            "disconnect" -> {
                val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                lastCustomSettingData = null
                lastPwdWearDetectStatus = null
                isHeartDetecting = false
                isSpo2Detecting = false
                isBreathDetecting = false
                isBpDetecting = false
                isTempDetecting = false
                isHrvDetecting = false
                isStressDetecting = false
                heartRetryRunnable?.let { mainHandler.removeCallbacks(it) }
                try {
                    currentMac?.let { mac ->
                        currentConnectStatusListener?.let { listener ->
                            VPOperateManager.getInstance().unregisterConnectStatusListener(mac, listener)
                        }
                    }
                } catch (_: Exception) {}
                currentConnectStatusListener = null

                VPOperateManager.getInstance().disconnectWatch(IBleWriteResponse {
                    if (isReplied.compareAndSet(false, true)) {
                        mainHandler.post { result.success(true) }
                    }
                })
            }
            "confirmDevicePwd" -> {
                val pwd = call.argument<String>("pwd") ?: "0000"
                Log.i(TAG, "[confirmDevicePwd] Sending password confirmation with isScienceSleep=true...")
                val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                VPOperateManager.getInstance().confirmDevicePwd(IBleWriteResponse { }, 
                object : IPwdDataListener {
                    override fun onPwdDataChange(pwdData: PwdData?) {
                        val status = pwdData?.getmStatus()
                        lastPwdWearDetectStatus = pwdData?.wearDetectFunction
                        val success = status == EPwdStatus.CHECK_AND_TIME_SUCCESS || status == EPwdStatus.CHECK_SUCCESS
                        Log.i(TAG, "[confirmDevicePwd] onPwdDataChange status=$status success=$success wearDetect=$lastPwdWearDetectStatus devVer=${pwdData?.deviceVersion}")
                        if (isReplied.compareAndSet(false, true)) {
                            mainHandler.post { result.success(success) }
                        }
                    }
                    override fun onConnectionConfirmTimeout() {
                        Log.e(TAG, "[confirmDevicePwd] TIMEOUT - no response from device")
                        if (isReplied.compareAndSet(false, true)) {
                            mainHandler.post { result.success(false) }
                        }
                    }
                }, 
                object : IDeviceFuctionDataListener {
                    override fun onFunctionSupportDataChange(functionSupport: FunctionDeviceSupportData?) {
                        if (functionSupport != null) {
                            val checkWearSupported = try {
                                FunctionCheckUtil.getInstance(context).checkCheckWear()
                            } catch (_: Exception) {
                                false
                            }
                            Log.i(
                                TAG,
                                "[deviceSupport] hr=${functionSupport.heartDetect} spo2=${functionSupport.spo2H} bp=${functionSupport.bp} temp=${functionSupport.temperatureFunction} hrv=${functionSupport.hrvFunction} allDayHrv=${functionSupport.allDayHrvFunc} stress=${functionSupport.stress} breath=${functionSupport.beathFunction} autoMeasure=${functionSupport.autoMeasure} ecg=${functionSupport.ecg} checkWear=$checkWearSupported wearDetect=$lastPwdWearDetectStatus skinType=${functionSupport.skinType} originVer=${functionSupport.originProtcolVersion}"
                            )
                            sendDeviceSupportEvent(functionSupport, checkWearSupported)
                        }
                    }
                    override fun onDeviceFunctionPackage1Report(p0: DeviceFunctionPackage1?) {}
                    override fun onDeviceFunctionPackage2Report(p0: DeviceFunctionPackage2?) {}
                    override fun onDeviceFunctionPackage3Report(p0: DeviceFunctionPackage3?) {}
                    override fun onDeviceFunctionPackage4Report(p0: DeviceFunctionPackage4?) {}
                    override fun onDeviceFunctionPackage5Report(p0: DeviceFunctionPackage5?) {}
                }, 
                object : ISocialMsgDataListener {
                    override fun onSocialMsgSupportDataChange(socailMsgData: FunctionSocailMsgData?) {}
                    override fun onSocialMsgSupportDataChange2(p0: FunctionSocailMsgData?) {}
                }, 
                object : ICustomSettingDataListener {
                    override fun OnSettingDataChange(customSettingData: CustomSettingData?) {
                        lastCustomSettingData = customSettingData
                        if (customSettingData != null) {
                            Log.i(
                                TAG,
                                "[customSetting] skin=${customSettingData.skin} skinLevel=${customSettingData.skinLevel} autoHr=${customSettingData.autoHeartDetect} autoBp=${customSettingData.autoBpDetect} autoHrv=${customSettingData.autoHrv} autoTemp=${customSettingData.autoTemperatureDetect} stress=${customSettingData.stressDetect} lowSpo2=${customSettingData.lowSpo2hRemain}"
                            )
                        }
                    }
                }, pwd, true)
            }
            "enableAutoDetectSettings" -> {
                val isConsumer = call.argument<Boolean>("isConsumer") ?: false
                val autoBp = call.argument<Boolean>("autoBp") ?: (!isConsumer)
                Log.i(TAG, "[enableAutoDetectSettings] Configuring background auto detect (isConsumer=$isConsumer, autoBp=$autoBp)...")
                
                // 1. SpO2 & Respiration Auto Detect (All day / Night)
                try {
                    val setting = AllSetSetting(EAllSetType.SPO2H_NIGHT_AUTO_DETECT, 0, 0, 23, 59, 1, 1)
                    VPOperateManager.getInstance().settingSpo2hAutoDetect(IBleWriteResponse { code ->
                        if (code != 0) Log.w(TAG, "[settingSpo2hAutoDetect] writeResponse code=$code")
                    }, object : IAllSetDataListener {
                        override fun onAllSetDataChangeListener(data: AllSetData?) {
                            Log.i(TAG, "[settingSpo2hAutoDetect] result=${data?.oprateResult} oprate=${data?.oprate}")
                        }
                    }, setting)
                } catch (e: Exception) {
                    Log.e(TAG, "[settingSpo2hAutoDetect] Error: ${e.message}")
                }

                // 2. Read-modify-write Custom Settings so skin wear monitoring and unsupported flags are preserved
                configureCustomSettingsSafe(autoBp)

                // 3. Ensure hardware wear check is enabled when supported by the watch
                enableWearDetectionIfSupported()

                result.success(true)
            }
            "readCheckWear" -> {
                val supported = try {
                    FunctionCheckUtil.getInstance(context).checkCheckWear()
                } catch (_: Exception) {
                    false
                }
                val enabled = lastPwdWearDetectStatus == EFunctionStatus.SUPPORT_OPEN
                Log.i(TAG, "[readCheckWear] supported=$supported wearDetect=$lastPwdWearDetectStatus enabled=$enabled")
                sendEvent(JSONObject().apply {
                    put("type", "checkWearStatus")
                    put("supported", supported)
                    put("isOpen", enabled)
                    put("status", lastPwdWearDetectStatus?.name ?: "UNKNOWN")
                })
                result.success(true)
            }
            "setCheckWear" -> {
                val isOpen = call.argument<Boolean>("isOpen") ?: true
                setWearDetectionSetting(isOpen) { ok ->
                    result.success(ok)
                }
            }
            "syncPersonInfo" -> {
                val sex = if (call.argument<Int>("sex") == 1) ESex.MAN else ESex.WOMEN
                val height = call.argument<Int>("height") ?: 170
                val weight = call.argument<Int>("weight") ?: 60
                val age = call.argument<Int>("age") ?: 25
                val targetStep = call.argument<Int>("targetStep") ?: 8000
                Log.i(TAG, "[syncPersonInfo] sex=$sex height=$height weight=$weight age=$age steps=$targetStep")
                val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                VPOperateManager.getInstance().syncPersonInfo(IBleWriteResponse { }, object : IPersonInfoDataListener {
                    override fun OnPersoninfoDataChange(status: EOprateStauts?) {
                        Log.i(TAG, "[syncPersonInfo] result status=$status")
                        if (isReplied.compareAndSet(false, true)) {
                            mainHandler.post { result.success(status == EOprateStauts.OPRATE_SUCCESS) }
                        }
                    }
                }, PersonInfoData(sex, height, weight, age, targetStep))
            }
            "startDetectHeart" -> {
                hrCallbacks = 0
                hrValidCount = 0
                hrWearErrorCount = 0
                hrBusyCount = 0
                hrRetries = 0
                hrLastStatus = null
                hrLastValidValue = 0
                hrFirstValidLogged = false
                Log.i(TAG, "[HR][Start]")
                isHeartDetecting = true
                startHeartDetectionWithRetry()
                result.success(true)
            }
            "stopDetectHeart" -> {
                val wasActive = isHeartDetecting
                isHeartDetecting = false
                heartRetryRunnable?.let { mainHandler.removeCallbacks(it) }
                VPOperateManager.getInstance().stopDetectHeart(IBleWriteResponse { })
                if (wasActive) {
                    Log.i(TAG, "[HR][Stop] cb=$hrCallbacks valid=$hrValidCount lastVal=$hrLastValidValue lastStatus=$hrLastStatus wearErr=$hrWearErrorCount busy=$hrBusyCount retries=$hrRetries")
                }
                result.success(true)
            }
            "startDetectSPO2" -> {
                isSpo2Detecting = true
                spo2Callbacks = 0
                spo2ValidCount = 0
                rrValidCount = 0
                spo2UnpassWearCount = 0
                spo2BusyCount = 0
                spo2LastSpState = null
                spo2LastDevState = null
                spo2LastVal = 0
                rrLastVal = 0
                spo2FirstValidLogged = false
                rrFirstValidLogged = false
                Log.i(TAG, "[SpO2][Start]")
                VPOperateManager.getInstance().startDetectSPO2H(IBleWriteResponse { },
                object : ISpo2hDataListener {
                    override fun onSpO2HADataChange(spo2Data: Spo2hData?) {
                        if (spo2Data != null) {
                            spo2Callbacks++
                            val devState = spo2Data.deviceState
                            if (spo2Data.spState != spo2LastSpState || devState != spo2LastDevState) {
                                Log.i(
                                    TAG,
                                    "[SpO2] state: ($spo2LastSpState,$spo2LastDevState) -> (${spo2Data.spState},$devState) val=${spo2Data.value} rr=${spo2Data.rateValue} checking=${spo2Data.isChecking} prog=${spo2Data.checkingProgress}"
                                )
                                spo2LastSpState = spo2Data.spState
                                spo2LastDevState = devState
                            }
                            if (devState == EDeviceStatus.UNPASS_WEAR) {
                                spo2UnpassWearCount++
                                emitWearError("spo2", "UNPASS_WEAR", spo2UnpassWearCount)
                                return
                            }
                            if (devState == EDeviceStatus.CHARGING) {
                                emitWearError("spo2", "CHARGING", 1, isCharging = true)
                                return
                            }
                            if (devState == EDeviceStatus.BUSY ||
                                devState == EDeviceStatus.DETECT_BP ||
                                devState == EDeviceStatus.DETECT_HEART ||
                                devState == EDeviceStatus.DETECT_AUTO_FIVE ||
                                devState == EDeviceStatus.DETECT_FTG ||
                                devState == EDeviceStatus.DETECT_PPG
                            ) {
                                spo2BusyCount++
                                emitSensorBusy("spo2", devState.name)
                            }

                            if (spo2Data.value in 50..100) {
                                spo2ValidCount++
                                spo2LastVal = spo2Data.value
                                if (!spo2FirstValidLogged) {
                                    spo2FirstValidLogged = true
                                    Log.i(TAG, "[SpO2] first valid spo2=${spo2Data.value} (cb=$spo2Callbacks devState=$devState)")
                                }
                                sendEvent(JSONObject().apply {
                                    put("type", "spo2")
                                    put("value", spo2Data.value)
                                })
                            }
                            if (spo2Data.rateValue in 5..60) {
                                rrValidCount++
                                rrLastVal = spo2Data.rateValue
                                if (!rrFirstValidLogged) {
                                    rrFirstValidLogged = true
                                    Log.i(TAG, "[SpO2] first valid rr=${spo2Data.rateValue} (cb=$spo2Callbacks devState=$devState)")
                                }
                                sendEvent(JSONObject().apply {
                                    put("type", "respiratoryRate")
                                    put("value", spo2Data.rateValue)
                                })
                            }
                        }
                    }
                })
                result.success(true)
            }
            "stopDetectSPO2" -> {
                val wasActive = isSpo2Detecting
                isSpo2Detecting = false
                VPOperateManager.getInstance().stopDetectSPO2H(IBleWriteResponse { },
                object : ISpo2hDataListener {
                    override fun onSpO2HADataChange(spo2Data: Spo2hData?) {}
                })
                if (wasActive) {
                    Log.i(
                        TAG,
                        "[SpO2][Stop] cb=$spo2Callbacks validSpo2=$spo2ValidCount(last=$spo2LastVal) validRr=$rrValidCount(last=$rrLastVal) lastState=($spo2LastSpState,$spo2LastDevState) unpassWear=$spo2UnpassWearCount busy=$spo2BusyCount"
                    )
                }
                result.success(true)
            }
            "isBreathSupported" -> {
                val hasBreath = try {
                    FunctionCheckUtil.getInstance(context).checkBreath()
                } catch (e: Exception) {
                    false
                }
                result.success(hasBreath)
            }
            "startDetectBreath" -> {
                val hasBreath = try {
                    FunctionCheckUtil.getInstance(context).checkBreath()
                } catch (e: Exception) {
                    false
                }
                if (!hasBreath) {
                    Log.d(TAG, "[Breath] Unsupported on hardware, skipping")
                    result.success(false)
                    return
                }
                isBreathDetecting = true
                breathCallbacks = 0
                breathValidCount = 0
                breathLastDevState = null
                breathLastVal = 0
                breathFirstValidLogged = false
                Log.i(TAG, "[Breath][Start]")
                VPOperateManager.getInstance().startDetectBreath(IBleWriteResponse { },
                object : IBreathDataListener {
                    override fun onDataChange(breathData: BreathData?) {
                        if (breathData != null) {
                            breathCallbacks++
                            val value = breathData.value
                            val devState = breathData.deviceStateEnum
                            if (devState != breathLastDevState) {
                                Log.i(TAG, "[Breath] devState: $breathLastDevState -> $devState (prog=${breathData.progressValue} val=$value)")
                                breathLastDevState = devState
                            }
                            if (value > 0) {
                                breathValidCount++
                                breathLastVal = value
                                if (!breathFirstValidLogged) {
                                    breathFirstValidLogged = true
                                    Log.i(TAG, "[Breath] first valid rr=$value (cb=$breathCallbacks devState=$devState)")
                                }
                                sendEvent(JSONObject().apply {
                                    put("type", "respiratoryRate")
                                    put("value", value)
                                })
                            }
                        }
                    }
                })
                result.success(true)
            }
            "stopDetectBreath" -> {
                val hasBreath = try {
                    FunctionCheckUtil.getInstance(context).checkBreath()
                } catch (e: Exception) {
                    false
                }
                if (!hasBreath) {
                    result.success(true)
                    return
                }
                val wasActive = isBreathDetecting
                isBreathDetecting = false
                VPOperateManager.getInstance().stopDetectBreath(IBleWriteResponse { },
                object : IBreathDataListener {
                    override fun onDataChange(breathData: BreathData?) {}
                })
                if (wasActive) {
                    Log.i(TAG, "[Breath][Stop] cb=$breathCallbacks valid=$breathValidCount lastVal=$breathLastVal lastDevState=$breathLastDevState")
                }
                result.success(true)
            }
            "startDetectBP" -> {
                isBpDetecting = true
                bpCallbacks = 0
                bpMaxProgress = 0
                bpLastStatus = null
                bpLastHigh = 0
                bpLastLow = 0
                bpWearOffCount = 0
                bpBusyCount = 0
                bpChargingCount = 0
                bpLowBatCount = 0
                bpCompletedLogged = false
                Log.i(TAG, "[BP][Start]")
                VPOperateManager.getInstance().startDetectBP(IBleWriteResponse { },
                object : IBPDetectDataListener {
                    override fun onDataChange(bpData: BpData?) {
                        if (bpData == null) return
                        bpCallbacks++
                        val status = bpData.status
                        val high = bpData.highPressure
                        val low = bpData.lowPressure
                        val progress = bpData.progress
                        if (progress > bpMaxProgress) bpMaxProgress = progress
                        if (status != bpLastStatus) {
                            Log.i(TAG, "[BP] status: $bpLastStatus -> $status (prog=$progress val=$high/$low)")
                            bpLastStatus = status
                        }
                        when (status) {
                            EBPDetectStatus.STATE_BP_WEAR_OFF -> {
                                bpWearOffCount++
                                emitWearError("bp", "STATE_BP_WEAR_OFF", bpWearOffCount)
                            }
                            EBPDetectStatus.STATE_BP_BUSY -> {
                                bpBusyCount++
                                emitSensorBusy("bp", "STATE_BP_BUSY")
                            }
                            EBPDetectStatus.STATE_BP_CHARGING -> {
                                bpChargingCount++
                                emitWearError("bp", "CHARGING", bpChargingCount, isCharging = true)
                            }
                            EBPDetectStatus.STATE_BP_LOW_BATTERY -> bpLowBatCount++
                            else -> {}
                        }
                        if (progress >= 100) {
                            bpLastHigh = high
                            bpLastLow = low
                            // Veepoo SDK valid systolic range [60-300], diastolic range [20-200]
                            if (high >= 60 && low >= 20) {
                                if (!bpCompletedLogged) {
                                    bpCompletedLogged = true
                                    Log.i(TAG, "[BP] complete: $high/$low status=$status (cb=$bpCallbacks)")
                                }
                                sendEvent(JSONObject().apply {
                                    put("type", "bloodPressure")
                                    put("sys", high)
                                    put("dia", low)
                                })
                            } else if (!bpCompletedLogged) {
                                bpCompletedLogged = true
                                Log.w(TAG, "[BP] Reading $high/$low discarded (status=$status, inconclusive)")
                            }
                        }
                    }
                }, EBPDetectModel.DETECT_MODEL_PUBLIC)
                result.success(true)
            }
            "stopDetectBP" -> {
                val wasActive = isBpDetecting
                isBpDetecting = false
                VPOperateManager.getInstance().stopDetectBP(IBleWriteResponse { }, EBPDetectModel.DETECT_MODEL_PUBLIC)
                if (wasActive) {
                    Log.i(TAG, "[BP][Stop] cb=$bpCallbacks maxProg=$bpMaxProgress last=$bpLastHigh/$bpLastLow lastStatus=$bpLastStatus wearOff=$bpWearOffCount busy=$bpBusyCount charging=$bpChargingCount lowBat=$bpLowBatCount")
                }
                result.success(true)
            }
            "startDetectTemp" -> {
                isTempDetecting = true
                tempCallbacks = 0
                tempMaxProgress = 0
                tempLastDevState = -1
                tempLastOprate = -1
                tempLastCore = 0f
                tempLastSkin = 0f
                tempFirstValidLogged = false
                Log.i(TAG, "[Temp][Start]")
                VPOperateManager.getInstance().startDetectTempture(IBleWriteResponse { },
                object : ITemptureDetectDataListener {
                    override fun onDataChange(tempData: TemptureDetectData?) {
                        if (tempData == null) return
                        tempCallbacks++
                        val progress = tempData.progress
                        val temp = tempData.tempture
                        val tempBase = tempData.temptureBase
                        val devState = tempData.deviceState
                        val oprate = tempData.oprate
                        if (progress > tempMaxProgress) tempMaxProgress = progress
                        if (devState != tempLastDevState || oprate != tempLastOprate) {
                            Log.i(TAG, "[Temp] state: (op=$tempLastOprate,dev=$tempLastDevState) -> (op=$oprate,dev=$devState) prog=$progress core=$temp skin=$tempBase")
                            tempLastDevState = devState
                            tempLastOprate = oprate
                        }
                        if (devState in 1..7) {
                            emitSensorBusy("temp", "DEV_BUSY_$devState")
                        }
                        if (temp > 0f || tempBase > 0f) {
                            tempLastCore = temp
                            tempLastSkin = tempBase
                            if (!tempFirstValidLogged) {
                                tempFirstValidLogged = true
                                Log.i(TAG, "[Temp] first valid core=$temp skin=$tempBase (prog=$progress dev=$devState)")
                            }
                            sendEvent(JSONObject().apply {
                                put("type", "temperature")
                                put("value", temp)
                                put("valueBase", tempBase)
                            })
                        }
                    }
                })
                result.success(true)
            }
            "stopDetectTemp" -> {
                val wasActive = isTempDetecting
                isTempDetecting = false
                VPOperateManager.getInstance().stopDetectTempture(IBleWriteResponse { },
                object : ITemptureDetectDataListener {
                    override fun onDataChange(tempData: TemptureDetectData?) {}
                })
                if (wasActive) {
                    Log.i(TAG, "[Temp][Stop] cb=$tempCallbacks maxProg=$tempMaxProgress op=$tempLastOprate devState=$tempLastDevState core=$tempLastCore skin=$tempLastSkin")
                }
                result.success(true)
            }
            "readSportStep" -> {
                VPOperateManager.getInstance().readSportStep(IBleWriteResponse { },
                object : ISportDataListener {
                    override fun onSportDataChange(sportData: SportData?) {
                        if (sportData != null) {
                            Log.i(TAG, "[sportData] steps=${sportData.step} dis=${sportData.dis} kcal=${sportData.kcal}")
                            sendEvent(JSONObject().apply {
                                put("type", "sportData")
                                put("step", sportData.step)
                                put("distance", sportData.dis)
                                put("calories", sportData.kcal)
                            })
                        }
                    }
                })
                result.success(true)
            }
            "startDetectHrv" -> {
                isHrvDetecting = true
                hrvCallbacks = 0
                hrvLastVal = 0
                hrvFailState = null
                hrvStopped = false
                Log.i(TAG, "[HRV][Start]")
                VPOperateManager.getInstance().startDetectHrv(IBleWriteResponse { },
                object : IHrvDetectListener {
                    override fun onHrvDetect(hrv: Int) {
                        hrvCallbacks++
                        if (hrv > 0) {
                            hrvLastVal = hrv
                            Log.i(TAG, "[HRV] value=$hrv")
                            sendEvent(JSONObject().apply {
                                put("type", "hrv")
                                put("value", hrv)
                            })
                        }
                    }
                    override fun onDetectFailed(detectState: HrvDetectState) {
                        hrvFailState = detectState
                        Log.w(TAG, "[HRV] failed state=$detectState code=${detectState.code} des=${detectState.des}")
                        if (detectState == HrvDetectState.WEAR_OFF) {
                            emitWearError("hrv", "WEAR_OFF", 1)
                        } else if (detectState == HrvDetectState.BUSY) {
                            emitSensorBusy("hrv", "BUSY")
                        }
                    }
                    override fun onDetectStop() {
                        hrvStopped = true
                        Log.i(TAG, "[HRV] onDetectStop")
                    }
                })
                result.success(true)
            }
            "stopDetectHrv" -> {
                val wasActive = isHrvDetecting
                isHrvDetecting = false
                VPOperateManager.getInstance().stopDetectHrv(IBleWriteResponse { }, object : IHrvDetectListener {
                    override fun onHrvDetect(hrv: Int) {}
                    override fun onDetectFailed(detectState: HrvDetectState) {}
                    override fun onDetectStop() {}
                })
                if (wasActive) {
                    Log.i(TAG, "[HRV][Stop] cb=$hrvCallbacks lastVal=$hrvLastVal failState=$hrvFailState stopped=$hrvStopped")
                }
                result.success(true)
            }
            "startDetectPressure" -> {
                isStressDetecting = true
                stressCallbacks = 0
                stressMaxProgress = 0
                stressLastVal = 0
                stressFailState = null
                stressStopped = false
                Log.i(TAG, "[Stress][Start]")
                VPOperateManager.getInstance().startDetectPressure(IBleWriteResponse { },
                object : IPressureDetectListener {
                    override fun onDetecting(progress: Int) {
                        stressCallbacks++
                        if (progress > stressMaxProgress) stressMaxProgress = progress
                    }
                    override fun onDetectSuccess(pressure: Int) {
                        stressLastVal = pressure
                        Log.i(TAG, "[Stress] value=$pressure")
                        if (pressure > 0) {
                            sendEvent(JSONObject().apply {
                                put("type", "stress")
                                put("value", pressure)
                            })
                        }
                    }
                    override fun onDetectFailed(detectState: PressureDetectState) {
                        stressFailState = detectState
                        Log.w(TAG, "[Stress] failed state=$detectState code=${detectState.code} des=${detectState.des}")
                        if (detectState == PressureDetectState.WEAR_OFF) {
                            emitWearError("stress", "WEAR_OFF", 1)
                        } else if (detectState == PressureDetectState.BUSY) {
                            emitSensorBusy("stress", "BUSY")
                        }
                    }
                    override fun onDetectStop() {
                        stressStopped = true
                        Log.i(TAG, "[Stress] onDetectStop")
                    }
                })
                result.success(true)
            }
            "stopDetectPressure" -> {
                val wasActive = isStressDetecting
                isStressDetecting = false
                VPOperateManager.getInstance().stopDetectPressure(IBleWriteResponse { })
                if (wasActive) {
                    Log.i(TAG, "[Stress][Stop] progCb=$stressCallbacks maxProg=$stressMaxProgress val=$stressLastVal failState=$stressFailState stopped=$stressStopped")
                }
                result.success(true)
            }
            "readBattery" -> {
                VPOperateManager.getInstance().readBattery(IBleWriteResponse { code ->
                    if (code != 0) Log.w(TAG, "[readBattery] writeResponse code=$code")
                }, object : IBatteryDataListener {
                    override fun onDataChange(batteryData: BatteryData?) {
                        if (batteryData != null) {
                            val level = if (batteryData.isPercent) batteryData.batteryPercent else batteryData.batteryLevel
                            Log.i(TAG, "[battery] level=$level (isPercent=${batteryData.isPercent})")
                            sendEvent(JSONObject().apply {
                                put("type", "battery")
                                put("value", level)
                            })
                        }
                    }
                })
                result.success(true)
            }
            "readSleepData" -> {
                Log.i(TAG, "[readSleepData] Reading sleep metrics...")
                readSleepFromDay(0) { total, deep, light, rem, wake, quality ->
                    if (total == 0) {
                        Log.i(TAG, "[readSleepData] Today sleep is 0, checking yesterday (day 1)...")
                        readSleepFromDay(1) { t1, d1, l1, r1, w1, q1 ->
                            sendSleepEvent(t1, d1, l1, r1, w1, q1)
                        }
                    } else {
                        sendSleepEvent(total, deep, light, rem, wake, quality)
                    }
                }
                result.success(true)
            }
            "readSpo2hOrigin" -> {
                val day = call.argument<Int>("day") ?: 0
                readSpo2hOriginFromDay(day) { latestSpo2, latestRr ->
                    if (latestSpo2 == 0 && latestRr == 0 && day == 0) {
                        readSpo2hOriginFromDay(1) { ySpo2, yRr ->
                            sendSpo2hOriginEvents(ySpo2, yRr)
                        }
                    } else {
                        sendSpo2hOriginEvents(latestSpo2, latestRr)
                    }
                }
                result.success(true)
            }
            "readOriginData" -> {
                val day = call.argument<Int>("day") ?: 0
                readOriginDataFromDay(day)
                result.success(true)
            }
            "startDetectEcg" -> {
                Log.i(TAG, "[startDetectEcg] Starting ECG detection...")
                var lastEcgStatus: String? = null
                var lastEcgUnpass: Boolean? = null
                var lastEcgMilestone = -1
                try {
                    VPOperateManager.getInstance().startDetectECG(IBleWriteResponse { code ->
                        if (code != 0) Log.w(TAG, "[startDetectEcg] writeResponse code=$code")
                    }, true, object : IECGDetectListener {
                        override fun onEcgDetectInfoChange(info: EcgDetectInfo?) {
                            Log.d(TAG, "[ecgInfo] freq=${info?.frequency} drawFreq=${info?.drawFrequency}")
                        }

                        override fun onEcgDetectStateChange(state: EcgDetectState?) {
                            if (state != null) {
                                val progress = state.progress
                                val statusName = state.deviceState?.name ?: "UNKNOWN"
                                val hr = if (state.hr1 > 0) state.hr1 else state.hr2
                                val hrv = state.hrv
                                val isUnpassWear = state.deviceState == EDeviceStatus.UNPASS_WEAR
                                val milestone = progress / 25
                                if (statusName != lastEcgStatus || isUnpassWear != lastEcgUnpass || milestone > lastEcgMilestone) {
                                    lastEcgStatus = statusName
                                    lastEcgUnpass = isUnpassWear
                                    lastEcgMilestone = milestone
                                    Log.i(TAG, "[ecgState] progress=$progress status=$statusName hr=$hr hrv=$hrv unpassWear=$isUnpassWear")
                                }
                                
                                sendEvent(JSONObject().apply {
                                    put("type", "ecgState")
                                    put("progress", progress)
                                    put("deviceStatus", statusName)
                                    put("unpassWear", isUnpassWear)
                                    put("hr", hr)
                                    put("hrv", hrv)
                                })
                            }
                        }

                        override fun onEcgADCChange(adc1: IntArray?, adc2: IntArray?) {
                            val array = adc1 ?: adc2
                            if (array != null && array.isNotEmpty()) {
                                val jsonArray = org.json.JSONArray()
                                for (v in array) {
                                    jsonArray.put(v)
                                }
                                sendEvent(JSONObject().apply {
                                    put("type", "ecgAdc")
                                    put("adc", jsonArray)
                                })
                            }
                        }

                        override fun onEcgDetectResultChange(resultData: EcgDetectResult?) {
                            if (resultData != null) {
                                Log.i(TAG, "[ecgResult] isSuccess=${resultData.isSuccess} aveHeart=${resultData.aveHeart} aveHrv=${resultData.aveHrv} aveQT=${resultData.aveQT} aveResRate=${resultData.aveResRate}")
                                sendEvent(JSONObject().apply {
                                    put("type", "ecgResult")
                                    put("isSuccess", resultData.isSuccess)
                                    put("aveHeart", resultData.aveHeart)
                                    put("aveHrv", resultData.aveHrv)
                                    put("aveQt", resultData.aveQT)
                                    put("aveResRate", resultData.aveResRate)
                                    put("diseaseResult", resultData.diseaseResult ?: 0)
                                })
                            }
                        }

                        override fun onEcgDetectDiagnosisChange(diag: EcgDiagnosis?) {
                            if (diag != null) {
                                Log.i(TAG, "[ecgDiagnosis] diseaseRisk=${diag.diseaseRisk} pressure=${diag.pressureIndex} fatigue=${diag.fatigueIndex} myocarditis=${diag.myocarditisRisk} chd=${diag.chdRisk}")
                                sendEvent(JSONObject().apply {
                                    put("type", "ecgDiagnosis")
                                    put("diseaseRisk", diag.diseaseRisk)
                                    put("pressureIndex", diag.pressureIndex)
                                    put("fatigueIndex", diag.fatigueIndex)
                                    put("myocarditisRisk", diag.myocarditisRisk)
                                    put("chdRisk", diag.chdRisk)
                                    put("angioscleroticRisk", diag.angioscleroticRisk)
                                })
                            }
                        }
                    })
                    result.success(true)
                } catch (e: UnsatisfiedLinkError) {
                    Log.e(TAG, "[startDetectEcg] UnsatisfiedLinkError: ${e.message}", e)
                    result.error("NATIVE_LIB_ERROR", "Failed to load libnative-lib.so: ${e.message}", null)
                } catch (e: Exception) {
                    Log.e(TAG, "[startDetectEcg] Error starting ECG: ${e.message}", e)
                    result.error("ECG_START_ERROR", e.message, null)
                }
            }
            "stopDetectEcg" -> {
                Log.i(TAG, "[stopDetectEcg] Stopping ECG detection...")
                try {
                    VPOperateManager.getInstance().stopDetectECG(IBleWriteResponse { code ->
                        Log.d(TAG, "[stopDetectEcg] writeResponse code=$code")
                    }, true, object : IECGDetectListener {
                        override fun onEcgDetectInfoChange(info: EcgDetectInfo?) {}
                        override fun onEcgDetectStateChange(state: EcgDetectState?) {}
                        override fun onEcgADCChange(adc1: IntArray?, adc2: IntArray?) {}
                        override fun onEcgDetectResultChange(resultData: EcgDetectResult?) {}
                        override fun onEcgDetectDiagnosisChange(diag: EcgDiagnosis?) {}
                    })
                    result.success(true)
                } catch (e: Throwable) {
                    Log.e(TAG, "[stopDetectEcg] Error stopping ECG: ${e.message}", e)
                    result.success(false)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun readSleepFromDay(dayNumber: Int, callback: (total: Int, deep: Int, light: Int, rem: Int, wake: Int, quality: Int) -> Unit) {
        VPOperateManager.getInstance().readSleepDataSingleDay(IBleWriteResponse { code ->
            Log.d(TAG, "[readSleepDataSingleDay] day=$dayNumber writeCode=$code")
        }, object : ISleepDataListener {
            override fun onSleepDataChange(dayStr: String?, sleepData: SleepData?) {
                if (sleepData != null) {
                    val deep = sleepData.deepSleepTime
                    val light = sleepData.lowSleepTime
                    val total = sleepData.allSleepTime
                    val wake = sleepData.wakeCount
                    val quality = sleepData.sleepQulity
                    Log.d(TAG, "[readSleepDataSingleDay] day=$dayNumber total=$total deep=$deep light=$light wake=$wake quality=$quality")
                    callback(total, deep, light, 0, wake, quality)
                } else {
                    callback(0, 0, 0, 0, 0, 0)
                }
            }
            override fun onSleepProgress(progress: Float) {}
            override fun onSleepProgressDetail(p0: String?, p1: Int) {}
            override fun onReadSleepComplete() {}
        }, dayNumber, 3)
    }

    private fun sendSleepEvent(total: Int, deep: Int, light: Int, rem: Int, wake: Int, quality: Int) {
        Log.i(TAG, "[sleepData] sendSleepEvent total=$total deep=$deep light=$light rem=$rem wake=$wake quality=$quality")
        sendEvent(JSONObject().apply {
            put("type", "sleepData")
            put("totalSleepMinutes", total)
            put("deepSleepMinutes", deep)
            put("lightSleepMinutes", light)
            put("remSleepMinutes", rem)
            put("wakeCount", wake)
            put("sleepQuality", quality)
        })
    }

    private fun isStatusSupported(status: EFunctionStatus?): Boolean =
        status != null && status != EFunctionStatus.UNSUPPORT && status != EFunctionStatus.UNKONW

    private fun emitWearError(sensor: String, reason: String, count: Int, isCharging: Boolean = false) {
        sendEvent(JSONObject().apply {
            put("type", "wearError")
            put("sensor", sensor)
            put("reason", reason)
            put("count", count)
            put("isCharging", isCharging)
        })
    }

    private fun emitSensorBusy(sensor: String, reason: String) {
        sendEvent(JSONObject().apply {
            put("type", "sensorBusy")
            put("sensor", sensor)
            put("reason", reason)
        })
    }

    private fun sendDeviceSupportEvent(functionSupport: FunctionDeviceSupportData, checkWearSupported: Boolean) {
        sendEvent(JSONObject().apply {
            put("type", "deviceSupport")
            put("hr", isStatusSupported(functionSupport.heartDetect))
            put("spo2", isStatusSupported(functionSupport.spo2H))
            put("bp", isStatusSupported(functionSupport.bp))
            put("temp", isStatusSupported(functionSupport.temperatureFunction))
            put("hrv", isStatusSupported(functionSupport.hrvFunction))
            put("stress", isStatusSupported(functionSupport.stress))
            put("breath", isStatusSupported(functionSupport.beathFunction))
            put("ecg", isStatusSupported(functionSupport.ecg))
            put("checkWear", checkWearSupported)
            put("wearDetectStatus", lastPwdWearDetectStatus?.name ?: "UNKNOWN")
        })
    }

    private fun buildSafeCustomSetting(existing: CustomSettingData?, autoBp: Boolean): CustomSetting {
        val customSetting = if (existing != null) {
            CustomSetting(existing)
        } else {
            CustomSetting(true, true, true, true, autoBp)
        }
        return customSetting.apply {
            setHaveMetricSystem(true)
            setMetricSystem(true)
            setIs24Hour(true)
            setOpenAutoHeartDetect(true)
            setOpenAutoBpDetect(autoBp)
            if (existing == null || isStatusSupported(existing.lowSpo2hRemain)) {
                setIsOpenSpo2hLowRemind(EFunctionStatus.SUPPORT_OPEN)
            }
            if (existing == null || isStatusSupported(existing.autoHrv)) {
                setIsOpenAutoHRV(EFunctionStatus.SUPPORT_OPEN)
            }
            if (existing == null || isStatusSupported(existing.autoTemperatureDetect)) {
                setIsOpenAutoTemperatureDetect(EFunctionStatus.SUPPORT_OPEN)
            }
            if (existing == null || isStatusSupported(existing.stressDetect)) {
                setStressDetect(EFunctionStatus.SUPPORT_OPEN)
            }
            temperatureUnit = ETemperatureUnit.CELSIUS
            bloodGlucoseUnit = EBloodGlucoseUnit.mmol_L
            uricAcidUnit = EUricAcidUnit.umol_L
            bloodFatUnit = EBloodFatUnit.mmol_L
        }
    }

    private fun writeCustomSetting(customSetting: CustomSetting) {
        VPOperateManager.getInstance().changeCustomSetting(IBleWriteResponse { code ->
            if (code != 0) Log.w(TAG, "[changeCustomSetting] writeResponse code=$code")
        }, object : ICustomSettingDataListener {
            override fun OnSettingDataChange(customSettingData: CustomSettingData?) {
                lastCustomSettingData = customSettingData
                Log.i(
                    TAG,
                    "[changeCustomSetting] status=${customSettingData?.status} skin=${customSettingData?.skin} skinLevel=${customSettingData?.skinLevel} autoHr=${customSettingData?.autoHeartDetect} autoBp=${customSettingData?.autoBpDetect} autoHrv=${customSettingData?.autoHrv} autoTemp=${customSettingData?.autoTemperatureDetect} stress=${customSettingData?.stressDetect} lowSpo2=${customSettingData?.lowSpo2hRemain}"
                )
            }
        }, customSetting)
    }

    private fun configureCustomSettingsSafe(autoBp: Boolean) {
        val existing = lastCustomSettingData
        if (existing != null) {
            try {
                writeCustomSetting(buildSafeCustomSetting(existing, autoBp))
            } catch (e: Exception) {
                Log.e(TAG, "[changeCustomSetting] Error: ${e.message}")
            }
            return
        }
        try {
            VPOperateManager.getInstance().readCustomSetting(IBleWriteResponse { code ->
                if (code != 0) Log.w(TAG, "[readCustomSetting] writeResponse code=$code")
            }, object : ICustomSettingDataListener {
                override fun OnSettingDataChange(customSettingData: CustomSettingData?) {
                    lastCustomSettingData = customSettingData
                    try {
                        writeCustomSetting(buildSafeCustomSetting(customSettingData, autoBp))
                    } catch (e: Exception) {
                        Log.e(TAG, "[changeCustomSetting] Error after read: ${e.message}")
                    }
                }
            })
        } catch (e: Exception) {
            Log.e(TAG, "[readCustomSetting] Error: ${e.message}")
        }
    }

    private fun enableWearDetectionIfSupported() {
        val supported = try {
            FunctionCheckUtil.getInstance(context).checkCheckWear()
        } catch (_: Exception) {
            false
        }
        if (!supported) {
            Log.d(TAG, "[checkWear] Not supported on device (wearDetect=$lastPwdWearDetectStatus)")
            return
        }
        if (lastPwdWearDetectStatus == EFunctionStatus.SUPPORT_OPEN) {
            Log.i(TAG, "[checkWear] Already enabled on device (SUPPORT_OPEN)")
            return
        }
        setWearDetectionSetting(true) { }
    }

    private fun setWearDetectionSetting(isOpen: Boolean, onDone: (Boolean) -> Unit) {
        val supported = try {
            FunctionCheckUtil.getInstance(context).checkCheckWear()
        } catch (_: Exception) {
            false
        }
        if (!supported) {
            mainHandler.post { onDone(false) }
            return
        }
        val setting = CheckWearSetting().apply { this.isOpen = isOpen }
        VPOperateManager.getInstance().setttingCheckWear(IBleWriteResponse { code ->
            if (code != 0) Log.w(TAG, "[setttingCheckWear] writeResponse code=$code")
        }, object : ICheckWearDataListener {
            override fun onCheckWearDataChange(checkWearData: CheckWearData?) {
                val state = checkWearData?.checkWearState
                val ok = state == ECheckWear.OPEN_SUCCESS || state == ECheckWear.CLOSE_SUCCESS
                if (state == ECheckWear.OPEN_SUCCESS) {
                    lastPwdWearDetectStatus = EFunctionStatus.SUPPORT_OPEN
                } else if (state == ECheckWear.CLOSE_SUCCESS) {
                    lastPwdWearDetectStatus = EFunctionStatus.SUPPORT_CLOSE
                }
                Log.i(TAG, "[setttingCheckWear] isOpen=$isOpen state=$state ok=$ok")
                mainHandler.post { onDone(ok) }
            }
        }, setting)
    }

    private fun startHeartDetectionWithRetry() {
        heartRetryRunnable?.let { mainHandler.removeCallbacks(it) }
        VPOperateManager.getInstance().startDetectHeart(IBleWriteResponse { },
            object : IHeartDataListener {
                override fun onDataChange(heartData: HeartData?) {
                    if (heartData != null) {
                        hrCallbacks++
                        val status = heartData.heartStatus
                        val value = heartData.data
                        if (status != hrLastStatus) {
                            Log.i(TAG, "[HR] status: $hrLastStatus -> $status (val=$value)")
                            hrLastStatus = status
                        }
                        if (status == EHeartStatus.STATE_HEART_BUSY) {
                            hrBusyCount++
                            emitSensorBusy("hr", "STATE_HEART_BUSY")
                        }
                        if (status != EHeartStatus.STATE_HEART_WEAR_ERROR && value > 20) {
                            hrValidCount++
                            hrLastValidValue = value
                            if (!hrFirstValidLogged) {
                                hrFirstValidLogged = true
                                Log.i(TAG, "[HR] first valid=$value status=$status (cb=$hrCallbacks wearErr=$hrWearErrorCount retries=$hrRetries)")
                            }
                            sendEvent(JSONObject().apply {
                                put("type", "heartRate")
                                put("value", value)
                            })
                        } else if (status == EHeartStatus.STATE_HEART_WEAR_ERROR) {
                            hrWearErrorCount++
                            if (hrWearErrorCount <= 3 || hrWearErrorCount % 5 == 0) {
                                Log.w(TAG, "[HR] WEAR_ERROR (#$hrWearErrorCount, cb=$hrCallbacks) -> continuing continuous stream")
                            }
                            emitWearError("hr", "STATE_HEART_WEAR_ERROR", hrWearErrorCount)
                        }
                    }
                }
            })
    }

    private fun readSpo2hOriginFromDay(dayNumber: Int, callback: (latestSpo2: Int, latestRr: Int) -> Unit) {
        var latestSpo2 = 0
        var latestRr = 0
        VPOperateManager.getInstance().readSpo2hOrigin(IBleWriteResponse { code ->
            if (code != 0) Log.d(TAG, "[readSpo2hOrigin] day=$dayNumber writeCode=$code")
        }, object : ISpo2hOriginDataListener {
            override fun onReadOriginProgress(progress: Float) {}
            override fun onReadOriginProgressDetail(p0: Int, p1: String?, p2: Int, p3: Int) {}
            override fun onSpo2hOriginListener(data: Spo2hOriginData?) {
                if (data != null) {
                    val oxy = data.oxygenValue
                    val rr = data.respirationRate
                    if (oxy > 0) latestSpo2 = oxy
                    if (rr > 0) latestRr = rr
                }
            }
            override fun onReadOriginComplete() {
                if (latestSpo2 > 0 || latestRr > 0) {
                    Log.i(TAG, "[readSpo2hOrigin] Loaded day=$dayNumber spo2=$latestSpo2 rr=$latestRr")
                }
                callback(latestSpo2, latestRr)
            }
        }, dayNumber)
    }

    private fun readOriginDataFromDay(dayNumber: Int) {
        val readAllDays = dayNumber < 0
        Log.i(TAG, "[readOriginData] Reading 5-minute historical origin data from band (allDays=$readAllDays, day=$dayNumber)...")
        val listener = object : IOriginData3Listener, IOriginDataListener {
            override fun onOriginFiveMinuteListDataChange(originList: List<OriginData3>?) {
                if (originList.isNullOrEmpty()) return
                Log.i(TAG, "[readOriginData] Received ${originList.size} 5-minute OriginData3 items from band")
                val recordsArray = org.json.JSONArray()
                for (item in originList) {
                    val mTime = item.getmTime()
                    val cal = mTime?.toCalendar()
                    val timestamp = cal?.timeInMillis ?: ((mTime?.timestampSeconds?.toLong() ?: 0L) * 1000L)
                    if (timestamp <= 0L) continue

                    // Extract SpO2 & RR from array if available
                    var spo2 = 0
                    val oxyArray = item.oxygens
                    if (oxyArray != null) {
                        for (ox in oxyArray) {
                            if (ox in 51..100) {
                                spo2 = ox
                                break
                            }
                        }
                    }

                    var rr = 0
                    val rrArray = item.resRates
                    if (rrArray != null) {
                        for (r in rrArray) {
                            if (r in 5..60) {
                                rr = r
                                break
                            }
                        }
                    }

                    // For OriginData3, heart rate can be in ppgs array or ecgs array or rateValue
                    var hr = item.rateValue
                    if (hr <= 0 && item.ppgs != null) {
                        for (p in item.ppgs) {
                            if (p in 30..220) {
                                hr = p
                                break
                            }
                        }
                    }
                    if (hr <= 0 && item.ecgs != null) {
                        for (e in item.ecgs) {
                            if (e in 30..220) {
                                hr = e
                                break
                            }
                        }
                    }

                    val sys = item.highValue
                    val dia = item.lowValue
                    val temp = item.temperature
                    val tempSkin = item.baseTemperature
                    val steps = item.stepValue
                    val cals = item.calValue
                    val dis = item.disValue
                    val stress = item.pressure

                    // Guard: skip entries where all vitals are zero
                    if (hr == 0 && sys == 0 && temp <= 0f && steps == 0 && spo2 == 0) continue

                    val obj = JSONObject().apply {
                        put("timestamp", timestamp)
                        put("hr", hr)
                        put("bpSys", sys)
                        put("bpDia", dia)
                        put("tempC", temp.toDouble())
                        put("tempSkin", tempSkin.toDouble())
                        put("steps", steps)
                        put("calories", cals)
                        put("distanceKm", dis)
                        put("stress", stress)
                        put("spo2", spo2)
                        put("respirationRate", rr)
                    }
                    recordsArray.put(obj)
                }

                if (recordsArray.length() > 0) {
                    sendEvent(JSONObject().apply {
                        put("type", "originVitalsHistory")
                        put("records", recordsArray)
                    })
                }
            }

            override fun onOringinFiveMinuteDataChange(item: OriginData?) {
                if (item == null) return
                val mTime = item.getmTime()
                val cal = mTime?.toCalendar()
                val timestamp = cal?.timeInMillis ?: ((mTime?.timestampSeconds?.toLong() ?: 0L) * 1000L)
                if (timestamp <= 0L) return

                val hr = item.rateValue
                val sys = item.highValue
                val dia = item.lowValue
                val temp = item.temperature
                val tempSkin = item.baseTemperature
                val steps = item.stepValue
                val cals = item.calValue
                val dis = item.disValue

                if (hr == 0 && sys == 0 && temp <= 0f && steps == 0) return

                val recordsArray = org.json.JSONArray()
                val obj = JSONObject().apply {
                    put("timestamp", timestamp)
                    put("hr", hr)
                    put("bpSys", sys)
                    put("bpDia", dia)
                    put("tempC", temp.toDouble())
                    put("tempSkin", tempSkin.toDouble())
                    put("steps", steps)
                    put("calories", cals)
                    put("distanceKm", dis)
                    put("stress", 0)
                    put("spo2", 0)
                    put("respirationRate", 0)
                }
                recordsArray.put(obj)

                sendEvent(JSONObject().apply {
                    put("type", "originVitalsHistory")
                    put("records", recordsArray)
                })
            }

            override fun onOriginHalfHourDataChange(halfHourData: OriginHalfHourData?) {}

            override fun onOringinHalfHourDataChange(originHalfHourData: OriginHalfHourData?) {}

            override fun onOriginHRVOriginListDataChange(hrvList: List<HRVOriginData>?) {
                if (hrvList.isNullOrEmpty()) return
                Log.i(TAG, "[readOriginData] Received ${hrvList.size} HRVOriginData items")
                val recordsArray = org.json.JSONArray()
                for (item in hrvList) {
                    val cal = item.getmTime()?.toCalendar()
                    val timestamp = cal?.timeInMillis ?: 0L
                    if (timestamp <= 0L || item.hrvValue <= 0) continue
                    recordsArray.put(JSONObject().apply {
                        put("timestamp", timestamp)
                        put("hrv", item.hrvValue)
                    })
                }
                if (recordsArray.length() > 0) {
                    sendEvent(JSONObject().apply {
                        put("type", "originHrvHistory")
                        put("records", recordsArray)
                    })
                }
            }

            override fun onOriginSpo2OriginListDataChange(spo2List: List<Spo2hOriginData>?) {
                if (spo2List.isNullOrEmpty()) return
                Log.i(TAG, "[readOriginData] Received ${spo2List.size} Spo2hOriginData items")
                val recordsArray = org.json.JSONArray()
                for (item in spo2List) {
                    val cal = item.getmTime()?.toCalendar()
                    val timestamp = cal?.timeInMillis ?: 0L
                    if (timestamp <= 0L) continue
                    recordsArray.put(JSONObject().apply {
                        put("timestamp", timestamp)
                        put("spo2", item.oxygenValue)
                        put("respirationRate", item.respirationRate)
                        put("hr", item.heartValue)
                    })
                }
                if (recordsArray.length() > 0) {
                    sendEvent(JSONObject().apply {
                        put("type", "originSpo2History")
                        put("records", recordsArray)
                    })
                }
            }

            override fun onReadOriginProgress(progress: Float) {}

            override fun onReadOriginProgressDetail(day: Int, date: String?, current: Int, total: Int) {}

            override fun onReadOriginComplete() {
                Log.i(TAG, "[readOriginData] Completed reading historical data from band")
                sendEvent(JSONObject().apply {
                    put("type", "originDataComplete")
                    put("day", dayNumber)
                })
            }
        }

        val writeResp = IBleWriteResponse { code ->
            if (code != 0) Log.w(TAG, "[readOriginData] writeCode=$code")
        }

        if (readAllDays) {
            VPOperateManager.getInstance().readOriginData(writeResp, listener, 3)
        } else {
            VPOperateManager.getInstance().readOriginDataSingleDay(writeResp, listener, dayNumber, 1, 3)
        }
    }

    private fun sendSpo2hOriginEvents(spo2: Int, rr: Int) {
        if (spo2 > 0) {
            sendEvent(JSONObject().apply {
                put("type", "spo2")
                put("value", spo2)
            })
        }
        if (rr > 0) {
            sendEvent(JSONObject().apply {
                put("type", "respiratoryRate")
                put("value", rr)
            })
        }
    }

    private fun sendEvent(jsonObject: JSONObject) {
        mainHandler.post {
            eventSink?.success(jsonObject.toString())
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        // Setup connection listener to stream connection states
        val macToRegister = currentMac ?: run {
            Log.d(TAG, "[onListen] Stream attached (no active MAC yet)")
            return
        }
        Log.i(TAG, "[onListen] Registering connection status listener for MAC=$macToRegister")
        VPOperateManager.getInstance().registerConnectStatusListener(macToRegister, object : IABleConnectStatusListener() {
            override fun onConnectStatusChanged(mac: String?, status: Int) {
                Log.i(TAG, "[connectionState] mac=$mac status=$status (${bleStatusLabel(status)})")
                sendEvent(JSONObject().apply {
                    put("type", "connectionState")
                    put("state", status)
                })
            }
        })
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
    }
}
