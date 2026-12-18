/*
 * OPC UA Mock Server for OPC_player testing
 *
 * Provides a local OPC UA server at opc.tcp://localhost:4840 with:
 * - Realistic address space (Objects, Types, Views)
 * - Variable nodes with changing values (temperature, pressure, counter, etc.)
 * - Method nodes (Add, Multiply, Reset)
 * - Event generation
 * - Multiple data types
 *
 * Build: see build.sh
 * Run:   ./mock_server
 */

#include "open62541.h"
#include <signal.h>
#include <stdlib.h>
#include <stdio.h>
#include <math.h>

static volatile UA_Boolean running = true;

static void stopHandler(int sig) {
    (void)sig;
    UA_LOG_INFO(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND, "Received stop signal");
    running = false;
}

/* ========================================================================
 * MARK: - Simulated Data
 * ======================================================================== */

static UA_Double temperature = 21.5;
static UA_Double pressure = 1013.25;
static UA_Double humidity = 45.0;
static UA_Double vibration = 0.02;
static UA_Double power = 120.0;
static UA_Double energy = 0.0;
static UA_Double flow = 12.0;
static UA_Int32 counter = 0;
static UA_Boolean machineRunning = false;
static UA_Float motorSpeed = 0.0f;
static UA_String statusText;
static UA_Double telemetryArray[5];
static UA_UInt32 eventCounter = 0;

/* ========================================================================
 * MARK: - Event Helper
 * ======================================================================== */

static void
emitEvent(UA_Server *server, const char *messageText, UA_UInt16 severity) {
    UA_NodeId eventNodeId;
    UA_StatusCode result = UA_Server_createEvent(
        server,
        UA_NODEID_NUMERIC(0, UA_NS0ID_BASEEVENTTYPE),
        &eventNodeId
    );

    if (result != UA_STATUSCODE_GOOD) {
        return;
    }

    UA_LocalizedText message = UA_LOCALIZEDTEXT("en-US", (char *)messageText);
    UA_Server_writeObjectProperty_scalar(server, eventNodeId,
        UA_QUALIFIEDNAME(0, "Message"), &message,
        &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]);

    UA_Server_writeObjectProperty_scalar(server, eventNodeId,
        UA_QUALIFIEDNAME(0, "Severity"), &severity,
        &UA_TYPES[UA_TYPES_UINT16]);

    UA_String sourceName = UA_STRING("MockServer");
    UA_Server_writeObjectProperty_scalar(server, eventNodeId,
        UA_QUALIFIEDNAME(0, "SourceName"),
        &sourceName,
        &UA_TYPES[UA_TYPES_STRING]);

    UA_Server_triggerEvent(server, eventNodeId,
        UA_NODEID_NUMERIC(0, UA_NS0ID_SERVER),
        NULL, UA_FALSE);
}

/* ========================================================================
 * MARK: - Callback: Update simulated values
 * ======================================================================== */

static void
updateSimulatedValues(UA_Server *server, void *data) {
    (void)data;

    /* Temperature: sine wave around 21.5, range 18-25 */
    temperature = 21.5 + 3.5 * sin((double)counter * 0.05);

    /* Pressure: random walk around 1013 */
    pressure += ((double)(rand() % 100) - 50.0) * 0.01;
    if (pressure < 990.0) pressure = 990.0;
    if (pressure > 1040.0) pressure = 1040.0;

    /* Humidity: gentle wave */
    humidity = 45.0 + 10.0 * sin((double)counter * 0.02);

    /* Vibration: small noise around 0.02 g */
    vibration = 0.02 + ((double)(rand() % 100) - 50.0) * 0.0002;

    /* Counter increments */
    counter++;

    /* Motor speed follows machine state */
    if (machineRunning) {
        if (motorSpeed < 1500.0f)
            motorSpeed += 50.0f;
    } else {
        if (motorSpeed > 0.0f)
            motorSpeed -= 100.0f;
        if (motorSpeed < 0.0f)
            motorSpeed = 0.0f;
    }

    /* Power and energy */
    power = 80.0 + (double)motorSpeed * 0.05;
    energy += power / 7200.0; /* Wh accumulation per 500ms */

    /* Flow: random walk */
    flow += ((double)(rand() % 100) - 50.0) * 0.01;
    if (flow < 5.0) flow = 5.0;
    if (flow > 20.0) flow = 20.0;

    /* Update telemetry array */
    telemetryArray[0] = temperature;
    telemetryArray[1] = pressure;
    telemetryArray[2] = humidity;
    telemetryArray[3] = motorSpeed;
    telemetryArray[4] = power;

    /* Write values to server */
    UA_Variant value;

    UA_Variant_setScalar(&value, &temperature, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Temperature"), value);

    UA_Variant_setScalar(&value, &pressure, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Pressure"), value);

    UA_Variant_setScalar(&value, &humidity, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Humidity"), value);

    UA_Variant_setScalar(&value, &vibration, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Vibration"), value);

    UA_Variant_setScalar(&value, &power, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Power"), value);

    UA_Variant_setScalar(&value, &energy, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Energy"), value);

    UA_Variant_setScalar(&value, &flow, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Flow"), value);

    UA_Variant_setScalar(&value, &counter, &UA_TYPES[UA_TYPES_INT32]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Counter"), value);

    UA_Variant_setScalar(&value, &machineRunning, &UA_TYPES[UA_TYPES_BOOLEAN]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "MachineRunning"), value);

    UA_Variant_setScalar(&value, &motorSpeed, &UA_TYPES[UA_TYPES_FLOAT]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "MotorSpeed"), value);

    UA_Variant_setArrayCopy(&value, telemetryArray, 5, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "TelemetryArray"), value);
    UA_Variant_clear(&value);

    /* Emit periodic and threshold events */
    eventCounter++;
    if (eventCounter % 10 == 0) {
        emitEvent(server, "Heartbeat: telemetry updated", 200);
    }
    if (eventCounter % 4 == 0) {
        emitEvent(server, "Process alarm", 600);   // deterministic high-severity event
    }
    if (vibration > 0.08) {
        emitEvent(server, "High vibration detected", 700);
    }
}

/* ========================================================================
 * MARK: - Method Callbacks
 * ======================================================================== */

static UA_StatusCode
addMethodCallback(UA_Server *server,
                  const UA_NodeId *sessionId, void *sessionHandle,
                  const UA_NodeId *methodId, void *methodContext,
                  const UA_NodeId *objectId, void *objectContext,
                  size_t inputSize, const UA_Variant *input,
                  size_t outputSize, UA_Variant *output) {
    (void)server; (void)sessionId; (void)sessionHandle;
    (void)methodId; (void)methodContext; (void)objectId; (void)objectContext;

    if (inputSize < 2)
        return UA_STATUSCODE_BADINVALIDARGUMENT;

    UA_Double a = *(UA_Double *)input[0].data;
    UA_Double b = *(UA_Double *)input[1].data;
    UA_Double result = a + b;

    UA_Variant_setScalarCopy(output, &result, &UA_TYPES[UA_TYPES_DOUBLE]);
    return UA_STATUSCODE_GOOD;
}

static UA_StatusCode
multiplyMethodCallback(UA_Server *server,
                       const UA_NodeId *sessionId, void *sessionHandle,
                       const UA_NodeId *methodId, void *methodContext,
                       const UA_NodeId *objectId, void *objectContext,
                       size_t inputSize, const UA_Variant *input,
                       size_t outputSize, UA_Variant *output) {
    (void)server; (void)sessionId; (void)sessionHandle;
    (void)methodId; (void)methodContext; (void)objectId; (void)objectContext;

    if (inputSize < 2)
        return UA_STATUSCODE_BADINVALIDARGUMENT;

    UA_Double a = *(UA_Double *)input[0].data;
    UA_Double b = *(UA_Double *)input[1].data;
    UA_Double result = a * b;

    UA_Variant_setScalarCopy(output, &result, &UA_TYPES[UA_TYPES_DOUBLE]);
    return UA_STATUSCODE_GOOD;
}

static UA_StatusCode
resetCounterCallback(UA_Server *server,
                     const UA_NodeId *sessionId, void *sessionHandle,
                     const UA_NodeId *methodId, void *methodContext,
                     const UA_NodeId *objectId, void *objectContext,
                     size_t inputSize, const UA_Variant *input,
                     size_t outputSize, UA_Variant *output) {
    (void)sessionId; (void)sessionHandle;
    (void)methodId; (void)methodContext; (void)objectId; (void)objectContext;
    (void)inputSize; (void)input; (void)outputSize; (void)output;

    counter = 0;
    UA_Variant value;
    UA_Variant_setScalar(&value, &counter, &UA_TYPES[UA_TYPES_INT32]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "Counter"), value);

    UA_LOG_INFO(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND, "Counter reset to 0");
    return UA_STATUSCODE_GOOD;
}

static UA_StatusCode
toggleMachineCallback(UA_Server *server,
                      const UA_NodeId *sessionId, void *sessionHandle,
                      const UA_NodeId *methodId, void *methodContext,
                      const UA_NodeId *objectId, void *objectContext,
                      size_t inputSize, const UA_Variant *input,
                      size_t outputSize, UA_Variant *output) {
    (void)sessionId; (void)sessionHandle;
    (void)methodId; (void)methodContext; (void)objectId; (void)objectContext;
    (void)inputSize; (void)input;

    machineRunning = !machineRunning;

    UA_Variant value;
    UA_Variant_setScalar(&value, &machineRunning, &UA_TYPES[UA_TYPES_BOOLEAN]);
    UA_Server_writeValue(server,
        UA_NODEID_STRING(1, "MachineRunning"), value);

    /* Return the new state */
    UA_Boolean newState = machineRunning;
    UA_Variant_setScalarCopy(output, &newState, &UA_TYPES[UA_TYPES_BOOLEAN]);

    UA_LOG_INFO(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND,
                "Machine toggled to %s", machineRunning ? "RUNNING" : "STOPPED");
    return UA_STATUSCODE_GOOD;
}

/* ========================================================================
 * MARK: - Add Variable Node Helper
 * ======================================================================== */

static void
addVariableNode(UA_Server *server, const char *name, const char *displayName,
                const char *description, UA_NodeId parentId,
                const UA_DataType *dataType, void *initialValue,
                UA_Byte accessLevel) {

    UA_VariableAttributes attr = UA_VariableAttributes_default;
    attr.displayName = UA_LOCALIZEDTEXT("en-US", (char *)displayName);
    attr.description = UA_LOCALIZEDTEXT("en-US", (char *)description);
    attr.accessLevel = accessLevel;
    attr.userAccessLevel = accessLevel;
    UA_Variant_setScalar(&attr.value, initialValue, dataType);

    UA_Server_addVariableNode(server,
        UA_NODEID_STRING(1, (char *)name),
        parentId,
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, (char *)name),
        UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE),
        attr, NULL, NULL);
}

/* ========================================================================
 * MARK: - Build Address Space
 * ======================================================================== */

static void
addSensorsFolder(UA_Server *server) {
    UA_ObjectAttributes oAttr = UA_ObjectAttributes_default;
    oAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Sensors");
    oAttr.description = UA_LOCALIZEDTEXT("en-US", "Simulated sensor readings");

    UA_Server_addObjectNode(server,
        UA_NODEID_STRING(1, "Sensors"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "Sensors"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_FOLDERTYPE),
        oAttr, NULL, NULL);

    UA_NodeId sensorsId = UA_NODEID_STRING(1, "Sensors");

    /* Temperature */
    addVariableNode(server, "Temperature", "Temperature",
                    "Ambient temperature in Celsius", sensorsId,
                    &UA_TYPES[UA_TYPES_DOUBLE], &temperature,
                    UA_ACCESSLEVELMASK_READ);

    /* Pressure */
    addVariableNode(server, "Pressure", "Pressure",
                    "Atmospheric pressure in hPa", sensorsId,
                    &UA_TYPES[UA_TYPES_DOUBLE], &pressure,
                    UA_ACCESSLEVELMASK_READ);

    /* Humidity */
    addVariableNode(server, "Humidity", "Humidity",
                    "Relative humidity in %", sensorsId,
                    &UA_TYPES[UA_TYPES_DOUBLE], &humidity,
                    UA_ACCESSLEVELMASK_READ);

    /* Vibration */
    addVariableNode(server, "Vibration", "Vibration",
                    "Vibration in g", sensorsId,
                    &UA_TYPES[UA_TYPES_DOUBLE], &vibration,
                    UA_ACCESSLEVELMASK_READ);

    /* Flow */
    addVariableNode(server, "Flow", "Flow",
                    "Flow rate in L/min", sensorsId,
                    &UA_TYPES[UA_TYPES_DOUBLE], &flow,
                    UA_ACCESSLEVELMASK_READ);
}

static void
addMachineFolder(UA_Server *server) {
    UA_ObjectAttributes oAttr = UA_ObjectAttributes_default;
    oAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Machine");
    oAttr.description = UA_LOCALIZEDTEXT("en-US", "Simulated machine control");

    UA_Server_addObjectNode(server,
        UA_NODEID_STRING(1, "Machine"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "Machine"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_FOLDERTYPE),
        oAttr, NULL, NULL);

    UA_NodeId machineId = UA_NODEID_STRING(1, "Machine");

    /* Counter (readable + writable) */
    addVariableNode(server, "Counter", "Counter",
                    "Production counter", machineId,
                    &UA_TYPES[UA_TYPES_INT32], &counter,
                    UA_ACCESSLEVELMASK_READ | UA_ACCESSLEVELMASK_WRITE);

    /* Machine Running state */
    addVariableNode(server, "MachineRunning", "Machine Running",
                    "Whether the machine is currently running", machineId,
                    &UA_TYPES[UA_TYPES_BOOLEAN], &machineRunning,
                    UA_ACCESSLEVELMASK_READ);

    /* Motor Speed */
    addVariableNode(server, "MotorSpeed", "Motor Speed",
                    "Current motor speed in RPM", machineId,
                    &UA_TYPES[UA_TYPES_FLOAT], &motorSpeed,
                    UA_ACCESSLEVELMASK_READ);

    /* Power */
    addVariableNode(server, "Power", "Power",
                    "Power usage in W", machineId,
                    &UA_TYPES[UA_TYPES_DOUBLE], &power,
                    UA_ACCESSLEVELMASK_READ);

    /* Energy */
    addVariableNode(server, "Energy", "Energy",
                    "Energy consumption in Wh", machineId,
                    &UA_TYPES[UA_TYPES_DOUBLE], &energy,
                    UA_ACCESSLEVELMASK_READ);

    /* Telemetry Array */
    UA_VariableAttributes tAttr = UA_VariableAttributes_default;
    tAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Telemetry Array");
    tAttr.description = UA_LOCALIZEDTEXT("en-US", "[Temp, Pressure, Humidity, MotorSpeed, Power]");
    tAttr.accessLevel = UA_ACCESSLEVELMASK_READ;
    tAttr.userAccessLevel = UA_ACCESSLEVELMASK_READ;
    UA_Variant_setArray(&tAttr.value, telemetryArray, 5, &UA_TYPES[UA_TYPES_DOUBLE]);
    UA_Server_addVariableNode(server,
        UA_NODEID_STRING(1, "TelemetryArray"),
        machineId,
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "TelemetryArray"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE),
        tAttr, NULL, NULL);

    /* Status text (writable string) */
    statusText = UA_STRING("Idle");
    UA_VariableAttributes sAttr = UA_VariableAttributes_default;
    sAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Status Text");
    sAttr.description = UA_LOCALIZEDTEXT("en-US", "Machine status message (writable)");
    sAttr.accessLevel = UA_ACCESSLEVELMASK_READ | UA_ACCESSLEVELMASK_WRITE;
    sAttr.userAccessLevel = UA_ACCESSLEVELMASK_READ | UA_ACCESSLEVELMASK_WRITE;
    UA_Variant_setScalar(&sAttr.value, &statusText, &UA_TYPES[UA_TYPES_STRING]);
    UA_Server_addVariableNode(server,
        UA_NODEID_STRING(1, "StatusText"),
        machineId,
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "StatusText"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE),
        sAttr, NULL, NULL);
}

static void
addDataTypesFolder(UA_Server *server) {
    /* A folder showing various OPC UA data types */
    UA_ObjectAttributes oAttr = UA_ObjectAttributes_default;
    oAttr.displayName = UA_LOCALIZEDTEXT("en-US", "DataTypes Demo");
    oAttr.description = UA_LOCALIZEDTEXT("en-US", "Examples of various OPC UA data types");

    UA_Server_addObjectNode(server,
        UA_NODEID_STRING(1, "DataTypesDemo"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "DataTypesDemo"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_FOLDERTYPE),
        oAttr, NULL, NULL);

    UA_NodeId demoId = UA_NODEID_STRING(1, "DataTypesDemo");
    UA_Byte accessRW = UA_ACCESSLEVELMASK_READ | UA_ACCESSLEVELMASK_WRITE;

    UA_Boolean boolVal = true;
    addVariableNode(server, "DemoBool", "Boolean Value", "A Boolean value",
                    demoId, &UA_TYPES[UA_TYPES_BOOLEAN], &boolVal, accessRW);

    UA_Byte byteVal = 42;
    addVariableNode(server, "DemoByte", "Byte Value", "A Byte value",
                    demoId, &UA_TYPES[UA_TYPES_BYTE], &byteVal, accessRW);

    UA_Int16 int16Val = -1234;
    addVariableNode(server, "DemoInt16", "Int16 Value", "An Int16 value",
                    demoId, &UA_TYPES[UA_TYPES_INT16], &int16Val, accessRW);

    UA_UInt16 uint16Val = 5678;
    addVariableNode(server, "DemoUInt16", "UInt16 Value", "A UInt16 value",
                    demoId, &UA_TYPES[UA_TYPES_UINT16], &uint16Val, accessRW);

    UA_Int32 int32Val = -100000;
    addVariableNode(server, "DemoInt32", "Int32 Value", "An Int32 value",
                    demoId, &UA_TYPES[UA_TYPES_INT32], &int32Val, accessRW);

    UA_UInt32 uint32Val = 999999;
    addVariableNode(server, "DemoUInt32", "UInt32 Value", "A UInt32 value",
                    demoId, &UA_TYPES[UA_TYPES_UINT32], &uint32Val, accessRW);

    UA_Int64 int64Val = -9999999999LL;
    addVariableNode(server, "DemoInt64", "Int64 Value", "An Int64 value",
                    demoId, &UA_TYPES[UA_TYPES_INT64], &int64Val, accessRW);

    UA_UInt64 uint64Val = 9999999999ULL;
    addVariableNode(server, "DemoUInt64", "UInt64 Value", "A UInt64 value",
                    demoId, &UA_TYPES[UA_TYPES_UINT64], &uint64Val, accessRW);

    UA_Float floatVal = 3.14159f;
    addVariableNode(server, "DemoFloat", "Float Value", "A Float value",
                    demoId, &UA_TYPES[UA_TYPES_FLOAT], &floatVal, accessRW);

    UA_Double doubleVal = 2.718281828459045;
    addVariableNode(server, "DemoDouble", "Double Value", "A Double value",
                    demoId, &UA_TYPES[UA_TYPES_DOUBLE], &doubleVal, accessRW);

    UA_String strVal = UA_STRING("Hello OPC UA!");
    UA_VariableAttributes strAttr = UA_VariableAttributes_default;
    strAttr.displayName = UA_LOCALIZEDTEXT("en-US", "String Value");
    strAttr.description = UA_LOCALIZEDTEXT("en-US", "A String value");
    strAttr.accessLevel = accessRW;
    strAttr.userAccessLevel = accessRW;
    UA_Variant_setScalar(&strAttr.value, &strVal, &UA_TYPES[UA_TYPES_STRING]);
    UA_Server_addVariableNode(server,
        UA_NODEID_STRING(1, "DemoString"),
        demoId, UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "DemoString"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE),
        strAttr, NULL, NULL);

    UA_DateTime dtVal = UA_DateTime_now();
    addVariableNode(server, "DemoDateTime", "DateTime Value", "A DateTime value",
                    demoId, &UA_TYPES[UA_TYPES_DATETIME], &dtVal, accessRW);
}

static void
addMethods(UA_Server *server) {
    UA_ObjectAttributes oAttr = UA_ObjectAttributes_default;
    oAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Methods");
    oAttr.description = UA_LOCALIZEDTEXT("en-US", "Callable OPC UA methods");

    UA_Server_addObjectNode(server,
        UA_NODEID_STRING(1, "Methods"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "Methods"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_FOLDERTYPE),
        oAttr, NULL, NULL);

    UA_NodeId methodsFolderId = UA_NODEID_STRING(1, "Methods");

    /* --- Add(a, b) -> result --- */
    {
        UA_Argument inputArgs[2];
        UA_Argument_init(&inputArgs[0]);
        inputArgs[0].description = UA_LOCALIZEDTEXT("en-US", "First operand");
        inputArgs[0].name = UA_STRING("A");
        inputArgs[0].dataType = UA_TYPES[UA_TYPES_DOUBLE].typeId;
        inputArgs[0].valueRank = UA_VALUERANK_SCALAR;

        UA_Argument_init(&inputArgs[1]);
        inputArgs[1].description = UA_LOCALIZEDTEXT("en-US", "Second operand");
        inputArgs[1].name = UA_STRING("B");
        inputArgs[1].dataType = UA_TYPES[UA_TYPES_DOUBLE].typeId;
        inputArgs[1].valueRank = UA_VALUERANK_SCALAR;

        UA_Argument outputArg;
        UA_Argument_init(&outputArg);
        outputArg.description = UA_LOCALIZEDTEXT("en-US", "Sum of A and B");
        outputArg.name = UA_STRING("Result");
        outputArg.dataType = UA_TYPES[UA_TYPES_DOUBLE].typeId;
        outputArg.valueRank = UA_VALUERANK_SCALAR;

        UA_MethodAttributes mAttr = UA_MethodAttributes_default;
        mAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Add");
        mAttr.description = UA_LOCALIZEDTEXT("en-US", "Adds two numbers");
        mAttr.executable = true;
        mAttr.userExecutable = true;

        UA_Server_addMethodNode(server,
            UA_NODEID_STRING(1, "Add"),
            methodsFolderId,
            UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT),
            UA_QUALIFIEDNAME(1, "Add"),
            mAttr, &addMethodCallback,
            2, inputArgs, 1, &outputArg, NULL, NULL);
    }

    /* --- Multiply(a, b) -> result --- */
    {
        UA_Argument inputArgs[2];
        UA_Argument_init(&inputArgs[0]);
        inputArgs[0].description = UA_LOCALIZEDTEXT("en-US", "First operand");
        inputArgs[0].name = UA_STRING("A");
        inputArgs[0].dataType = UA_TYPES[UA_TYPES_DOUBLE].typeId;
        inputArgs[0].valueRank = UA_VALUERANK_SCALAR;

        UA_Argument_init(&inputArgs[1]);
        inputArgs[1].description = UA_LOCALIZEDTEXT("en-US", "Second operand");
        inputArgs[1].name = UA_STRING("B");
        inputArgs[1].dataType = UA_TYPES[UA_TYPES_DOUBLE].typeId;
        inputArgs[1].valueRank = UA_VALUERANK_SCALAR;

        UA_Argument outputArg;
        UA_Argument_init(&outputArg);
        outputArg.description = UA_LOCALIZEDTEXT("en-US", "Product of A and B");
        outputArg.name = UA_STRING("Result");
        outputArg.dataType = UA_TYPES[UA_TYPES_DOUBLE].typeId;
        outputArg.valueRank = UA_VALUERANK_SCALAR;

        UA_MethodAttributes mAttr = UA_MethodAttributes_default;
        mAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Multiply");
        mAttr.description = UA_LOCALIZEDTEXT("en-US", "Multiplies two numbers");
        mAttr.executable = true;
        mAttr.userExecutable = true;

        UA_Server_addMethodNode(server,
            UA_NODEID_STRING(1, "Multiply"),
            methodsFolderId,
            UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT),
            UA_QUALIFIEDNAME(1, "Multiply"),
            mAttr, &multiplyMethodCallback,
            2, inputArgs, 1, &outputArg, NULL, NULL);
    }

    /* --- ResetCounter() --- */
    {
        UA_MethodAttributes mAttr = UA_MethodAttributes_default;
        mAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Reset Counter");
        mAttr.description = UA_LOCALIZEDTEXT("en-US", "Resets the production counter to zero");
        mAttr.executable = true;
        mAttr.userExecutable = true;

        UA_Server_addMethodNode(server,
            UA_NODEID_STRING(1, "ResetCounter"),
            methodsFolderId,
            UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT),
            UA_QUALIFIEDNAME(1, "ResetCounter"),
            mAttr, &resetCounterCallback,
            0, NULL, 0, NULL, NULL, NULL);
    }

    /* --- ToggleMachine() -> newState --- */
    {
        UA_Argument outputArg;
        UA_Argument_init(&outputArg);
        outputArg.description = UA_LOCALIZEDTEXT("en-US", "New machine state");
        outputArg.name = UA_STRING("NewState");
        outputArg.dataType = UA_TYPES[UA_TYPES_BOOLEAN].typeId;
        outputArg.valueRank = UA_VALUERANK_SCALAR;

        UA_MethodAttributes mAttr = UA_MethodAttributes_default;
        mAttr.displayName = UA_LOCALIZEDTEXT("en-US", "Toggle Machine");
        mAttr.description = UA_LOCALIZEDTEXT("en-US", "Toggles machine running state");
        mAttr.executable = true;
        mAttr.userExecutable = true;

        UA_Server_addMethodNode(server,
            UA_NODEID_STRING(1, "ToggleMachine"),
            methodsFolderId,
            UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT),
            UA_QUALIFIEDNAME(1, "ToggleMachine"),
            mAttr, &toggleMachineCallback,
            0, NULL, 1, &outputArg, NULL, NULL);
    }
}

/* ========================================================================
 * MARK: - Historizing node (for testing HistoryRead / HistoryUpdate)
 * ======================================================================== */

static void addHistorizingNode(UA_Server *server, UA_HistoryDataGathering gathering) {
    UA_VariableAttributes attr = UA_VariableAttributes_default;
    attr.displayName = UA_LOCALIZEDTEXT("en-US", "HistTemperature");
    UA_Double initial = 20.0;
    UA_Variant_setScalar(&attr.value, &initial, &UA_TYPES[UA_TYPES_DOUBLE]);
    attr.dataType = UA_TYPES[UA_TYPES_DOUBLE].typeId;
    attr.accessLevel = UA_ACCESSLEVELMASK_READ | UA_ACCESSLEVELMASK_WRITE |
                       UA_ACCESSLEVELMASK_HISTORYREAD | UA_ACCESSLEVELMASK_HISTORYWRITE;
    attr.historizing = true;

    UA_NodeId nodeId = UA_NODEID_STRING(1, "HistTemperature");
    UA_Server_addVariableNode(server, nodeId,
        UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),
        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
        UA_QUALIFIEDNAME(1, "HistTemperature"),
        UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE),
        attr, NULL, NULL);

    UA_HistorizingNodeIdSettings setting;
    setting.historizingBackend = UA_HistoryDataBackend_Memory(1, 100);
    setting.maxHistoryDataResponseSize = 100;
    setting.historizingUpdateStrategy = UA_HISTORIZINGUPDATESTRATEGY_POLL;
    setting.pollingInterval = 1000;
    setting.userContext = NULL;
    gathering.registerNodeId(server, gathering.context, &nodeId, setting);
}

/* ========================================================================
 * MARK: - Main
 * ======================================================================== */

int main(void) {
    signal(SIGINT, stopHandler);
    signal(SIGTERM, stopHandler);

    UA_Server *server = UA_Server_new();
    UA_ServerConfig *config = UA_Server_getConfig(server);

    /* TEST FIXTURE ONLY (not shipped): generate a self-signed application
       instance certificate so the server offers Sign / Sign&Encrypt endpoints
       in addition to None. This lets the iOPCPlayer client exercise its
       server-certificate trust (TOFU) flow end-to-end against a real
       encrypted endpoint. If generation fails we fall back to None-only. */
    UA_ByteString srvCert = UA_BYTESTRING_NULL;
    UA_ByteString srvKey  = UA_BYTESTRING_NULL;
    {
        UA_String subject[3];
        subject[0] = UA_STRING((char *)"C=DE");
        subject[1] = UA_STRING((char *)"O=iOPCPlayer Mock");
        subject[2] = UA_STRING((char *)"CN=OPC UA Mock Server@localhost");
        UA_String subjectAltName[2];
        subjectAltName[0] = UA_STRING((char *)"DNS:localhost");
        subjectAltName[1] = UA_STRING((char *)"URI:urn:opcua:mock:server");

        UA_UInt16 keySizeBits = 2048;   /* faster keygen than the 4096 default */
        UA_KeyValuePair kvp;
        kvp.key = UA_QUALIFIEDNAME(0, (char *)"key-size-bits");
        UA_Variant_setScalar(&kvp.value, &keySizeBits, &UA_TYPES[UA_TYPES_UINT16]);
        UA_KeyValueMap params;
        params.mapSize = 1;
        params.map = &kvp;

        UA_StatusCode certRc = UA_CreateCertificate(
            UA_Log_Stdout, subject, 3, subjectAltName, 2,
            UA_CERTIFICATEFORMAT_DER, &params, &srvKey, &srvCert);
        if (certRc != UA_STATUSCODE_GOOD) {
            printf("  WARNING: self-signed cert generation failed (0x%08x) — None only\n", certRc);
            UA_ByteString_clear(&srvCert);
            UA_ByteString_clear(&srvKey);
            srvCert = UA_BYTESTRING_NULL;
            srvKey = UA_BYTESTRING_NULL;
        }
    }

    if (srvCert.length > 0) {
        UA_ServerConfig_setDefaultWithSecurityPolicies(
            config, 4840, &srvCert, &srvKey,
            NULL, 0, NULL, 0, NULL, 0);
        /* We are testing CLIENT-side server-cert trust, so the server itself
           accepts any client certificate (no client-cert trust list needed). */
        config->secureChannelPKI.clear(&config->secureChannelPKI);
        UA_CertificateVerification_AcceptAll(&config->secureChannelPKI);
        config->sessionPKI.clear(&config->sessionPKI);
        UA_CertificateVerification_AcceptAll(&config->sessionPKI);
        printf("  Security: None + Basic256Sha256 (Sign / Sign&Encrypt)\n");
    } else {
        UA_ServerConfig_setDefault(config);
    }
    UA_ByteString_clear(&srvCert);
    UA_ByteString_clear(&srvKey);

    /* Set server description */
    config->applicationDescription.applicationName =
        UA_LOCALIZEDTEXT_ALLOC("en-US", "OPC UA Mock Server");
    config->applicationDescription.applicationUri =
        UA_STRING_ALLOC("urn:opcua:mock:server");
    config->applicationDescription.productUri =
        UA_STRING_ALLOC("urn:opcua:mock:server");

    /* Add custom namespace */
    UA_Server_addNamespace(server, "urn:opcua:mock:namespace");

    /* In-memory history database (for HistoryRead/HistoryUpdate testing) */
    UA_HistoryDataGathering gathering = UA_HistoryDataGathering_Default(1);
    config->historyDatabase = UA_HistoryDatabase_default(gathering);

    printf("\n");
    printf("=============================================\n");
    printf("  OPC UA Mock Server for OPC_player\n");
    printf("=============================================\n");
    printf("\n");
    printf("  Endpoint: opc.tcp://localhost:4840\n");
    printf("  Namespace: urn:opcua:mock:namespace (ns=1)\n");
    printf("\n");
    printf("  Address Space:\n");
    printf("    Objects/Sensors/\n");
    printf("      - Temperature (Double, read-only)\n");
    printf("      - Pressure (Double, read-only)\n");
    printf("      - Humidity (Double, read-only)\n");
    printf("      - Vibration (Double, read-only)\n");
    printf("      - Flow (Double, read-only)\n");
    printf("    Objects/Machine/\n");
    printf("      - Counter (Int32, read-write)\n");
    printf("      - MachineRunning (Boolean, read-only)\n");
    printf("      - MotorSpeed (Float, read-only)\n");
    printf("      - Power (Double, read-only)\n");
    printf("      - Energy (Double, read-only)\n");
    printf("      - TelemetryArray (Double[], read-only)\n");
    printf("      - StatusText (String, read-write)\n");
    printf("    Objects/DataTypesDemo/\n");
    printf("      - Various data type examples\n");
    printf("    Objects/Methods/\n");
    printf("      - Add(A, B) -> Result\n");
    printf("      - Multiply(A, B) -> Result\n");
    printf("      - ResetCounter()\n");
    printf("      - ToggleMachine() -> NewState\n");
    printf("\n");
    printf("  Values update every 500ms\n");
    printf("  Press Ctrl+C to stop\n");
    printf("\n");

    /* Build address space */
    addSensorsFolder(server);
    addMachineFolder(server);
    addDataTypesFolder(server);
    addMethods(server);
    addHistorizingNode(server, gathering);

    /* Add repeated callback to update simulated values every 500ms */
    UA_Server_addRepeatedCallback(server, updateSimulatedValues, NULL, 500, NULL);

    /* Run server */
    UA_StatusCode retval = UA_Server_run(server, &running);

    UA_Server_delete(server);

    printf("\nServer stopped. Exit code: 0x%08x\n", retval);
    return retval == UA_STATUSCODE_GOOD ? EXIT_SUCCESS : EXIT_FAILURE;
}
