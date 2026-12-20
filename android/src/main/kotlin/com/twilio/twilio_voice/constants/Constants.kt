package com.twilio.twilio_voice.constants

object Constants {

    const val DEFAULT_UNKNOWN_CALLER: String = "Unknown Caller"
    const val PARAM_FROM: String = "From"
    const val PARAM_TO: String = "To"
    const val PARAM_CALL_SID: String = "CallSid"

    const val PARAM_TYPE: String = "NOTIFICATION_ACTION_TYPE"

    const val PARAM_LOG_LEVEL: String = "logLevel"
    const val PARAM_CODEC_PREFERENCES: String = "codecPreferences"
    const val PARAM_CLOSE_PROTECTION: String = "closeProtection"
    const val PARAM_ALLOW_INCOMING_WHILE_BUSY: String = "allowIncomingWhileBusy"

    const val PARAM_CONNECT_PARAMS: String = "params"

    const val kDefaultCaller: String = "defaultCaller"

    // Incoming call display modes, see setIncomingCallDisplay.
    const val INCOMING_CALL_DISPLAY_CALLER: String = "caller"
    const val INCOMING_CALL_DISPLAY_CALLER_AND_RECIPIENT: String = "callerAndRecipient"
    const val INCOMING_CALL_DISPLAY_RECIPIENT: String = "recipient"
    val INCOMING_CALL_DISPLAY_MODES = setOf(
        INCOMING_CALL_DISPLAY_CALLER, INCOMING_CALL_DISPLAY_CALLER_AND_RECIPIENT, INCOMING_CALL_DISPLAY_RECIPIENT,
    )
    const val kDEVICETOKEN: String = "DEVICETOKEN"
}