import * as cdk from "aws-cdk-lib/core";
import { Match, Template } from "aws-cdk-lib/assertions";

import { InfraStack } from "../lib/infra-stack";

function synthesizeTemplate(): Template {
  const app = new cdk.App();
  const stack = new InfraStack(app, "TestStack");
  return Template.fromStack(stack);
}

test("keeps the Gemini credential in a retained secret without template plaintext", () => {
  const template = synthesizeTemplate();

  template.hasResource("AWS::SecretsManager::Secret", {
    DeletionPolicy: "Retain",
    UpdateReplacePolicy: "Retain",
    Properties: {
      Name: "echo-insights/gemini-api-key",
    },
  });

  const secrets = template.findResources("AWS::SecretsManager::Secret");
  // The Gemini key, the Mem0 writer and read-only connection strings, the erase secret and the Supabase
  // service-role key; none has a plaintext value.
  expect(Object.values(secrets)).toHaveLength(5);
  for (const secret of Object.values(secrets)) {
    expect(secret).not.toHaveProperty("Properties.SecretString");
  }
});

test("exposes authenticated live-session, graph-extraction and close-session routes", () => {
  const template = synthesizeTemplate();

  template.resourceCountIs("AWS::Lambda::Function", 8);
  template.hasResourceProperties("AWS::ApiGatewayV2::Authorizer", {
    AuthorizerType: "REQUEST",
    EnableSimpleResponses: true,
    IdentitySource: ["$request.header.Authorization"],
    // Cached per token for 5 minutes (see infra-stack.ts).
    AuthorizerResultTtlInSeconds: 300,
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Route", {
    AuthorizationType: "CUSTOM",
    RouteKey: "POST /v1/notebooks/{notebookId}/live-sessions",
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Route", {
    AuthorizationType: "CUSTOM",
    RouteKey: "POST /v1/notebooks/{notebookId}/extractions",
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Route", {
    AuthorizationType: "CUSTOM",
    RouteKey: "POST /v1/notebooks/{notebookId}/close",
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Route", {
    AuthorizationType: "CUSTOM",
    RouteKey: "POST /v1/notebooks/{notebookId}/brief",
  });
  template.resourceCountIs("AWS::ApiGatewayV2::Authorizer", 1);
  template.resourceCountIs("AWS::ApiGatewayV2::Route", 9);
  template.hasResourceProperties("AWS::ApiGatewayV2::Stage", {
    StageName: "$default",
    AutoDeploy: true,
    DefaultRouteSettings: {
      ThrottlingBurstLimit: 20,
      ThrottlingRateLimit: 10,
    },
    // LM-46: every model-backed route has its own throttle.
    RouteSettings: {
      "POST /v1/live-sessions": { ThrottlingBurstLimit: 40, ThrottlingRateLimit: 20 },
      "POST /v1/notebooks/{notebookId}/live-sessions": {
        ThrottlingBurstLimit: 40,
        ThrottlingRateLimit: 20,
      },
      "POST /v1/notebooks/{notebookId}/extractions": {
        ThrottlingBurstLimit: 40,
        ThrottlingRateLimit: 20,
      },
      "POST /v1/memory/search": { ThrottlingBurstLimit: 40, ThrottlingRateLimit: 20 },
      "POST /v1/memory/backfill": { ThrottlingBurstLimit: 10, ThrottlingRateLimit: 3 },
      "POST /v1/memory/erase": { ThrottlingBurstLimit: 5, ThrottlingRateLimit: 2 },
      "POST /v1/notebooks/{notebookId}/close": {
        ThrottlingBurstLimit: 40,
        ThrottlingRateLimit: 20,
      },
      "POST /v1/notebooks/{notebookId}/brief": {
        ThrottlingBurstLimit: 40,
        ThrottlingRateLimit: 20,
      },
    },
  });
  template.hasResourceProperties("AWS::IAM::Policy", {
    PolicyDocument: {
      Statement: Match.arrayWith([
        Match.objectLike({
          Action: Match.arrayWith(["secretsmanager:GetSecretValue"]),
          Effect: "Allow",
          Resource: Match.objectLike({ Ref: Match.anyValue() }),
        }),
      ]),
    },
  });
});

test("creates the stage after the routes its throttles name", () => {
  const template = synthesizeTemplate();
  const routes = Object.keys(template.findResources("AWS::ApiGatewayV2::Route"));
  const [stage] = Object.values(template.findResources("AWS::ApiGatewayV2::Stage"));

  expect(routes).toHaveLength(9);
  expect(Object.keys(stage.Properties.RouteSettings)).toHaveLength(9);
  expect(stage.DependsOn).toEqual(expect.arrayContaining(routes));
});

test("retains a server-side extraction retry cache", () => {
  const template = synthesizeTemplate();

  template.hasResource("AWS::DynamoDB::Table", {
    DeletionPolicy: "Retain",
    UpdateReplacePolicy: "Retain",
    Properties: {
      BillingMode: "PAY_PER_REQUEST",
      KeySchema: [{ AttributeName: "id", KeyType: "HASH" }],
      TimeToLiveSpecification: {
        AttributeName: "expiresAt",
        Enabled: true,
      },
    },
  });
});

test("exposes a user-scoped live-session route on the same broker and authorizer", () => {
  const template = synthesizeTemplate();

  const routes = Object.values(template.findResources("AWS::ApiGatewayV2::Route")) as Array<{
    Properties: Record<string, unknown>;
  }>;
  const userRoute = routes.find((route) => route.Properties.RouteKey === "POST /v1/live-sessions");
  const notebookRoute = routes.find(
    (route) => route.Properties.RouteKey === "POST /v1/notebooks/{notebookId}/live-sessions",
  );

  expect(userRoute).toBeDefined();
  expect(userRoute!.Properties.AuthorizationType).toBe("CUSTOM");
  expect(userRoute!.Properties.AuthorizerId).toEqual(notebookRoute!.Properties.AuthorizerId);
  expect(userRoute!.Properties.Target).toEqual(notebookRoute!.Properties.Target);

  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Issues short-lived, constrained Gemini Live credentials",
    Environment: {
      Variables: Match.objectLike({
        LIVE_SESSION_START_WINDOW_SECONDS: "600",
      }),
    },
  });
});

test("keeps the web origin and worker reservations optional", () => {
  const template = synthesizeTemplate();

  template.hasParameter("WebOrigin", { Default: "", AllowedPattern: "^$|https?://[^/]+" });
  template.hasParameter("WorkerReservedConcurrency", { Type: "Number", Default: 0, MinValue: 0 });
  template.hasCondition("HasWebOrigin", Match.anyValue());
  template.hasCondition("HasWorkerReservation", Match.anyValue());
  template.hasResourceProperties("AWS::ApiGatewayV2::Api", {
    CorsConfiguration: { "Fn::If": ["HasWebOrigin", Match.anyValue(), { Ref: "AWS::NoValue" }] },
  });
  const reservation = {
    "Fn::If": [
      "HasWorkerReservation",
      { Ref: "WorkerReservedConcurrency" },
      { Ref: "AWS::NoValue" },
    ],
  };
  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Issues short-lived, constrained Gemini Live credentials",
    ReservedConcurrentExecutions: reservation,
  });
  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Extracts validated graph patches without exposing Gemini credentials",
    ReservedConcurrentExecutions: reservation,
  });
  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Writes the closing card for a conversation without exposing Gemini credentials",
    ReservedConcurrentExecutions: reservation,
  });
  template.hasResourceProperties("AWS::Lambda::Function", {
    Handler: "brief-index.handler",
    ReservedConcurrentExecutions: reservation,
  });
});

test("runs the session closer with its own card model and a 30 s timeout", () => {
  const template = synthesizeTemplate();

  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Writes the closing card for a conversation without exposing Gemini credentials",
    Timeout: 30,
    Environment: {
      Variables: Match.objectLike({
        GEMINI_SECRET_ARN: Match.anyValue(),
        GEMINI_CARD_MODEL: "gemini-2.5-flash",
      }),
    },
  });

  const routes = Object.values(template.findResources("AWS::ApiGatewayV2::Route")) as Array<{
    Properties: Record<string, unknown>;
  }>;
  const closeRoute = routes.find(
    (route) => route.Properties.RouteKey === "POST /v1/notebooks/{notebookId}/close",
  );
  const extractionRoute = routes.find(
    (route) => route.Properties.RouteKey === "POST /v1/notebooks/{notebookId}/extractions",
  );
  expect(closeRoute!.Properties.AuthorizerId).toEqual(extractionRoute!.Properties.AuthorizerId);
  expect(closeRoute!.Properties.Target).not.toEqual(extractionRoute!.Properties.Target);
});

test("runs the session brief writer with its brief and TTS models and a 30 s timeout", () => {
  const template = synthesizeTemplate();

  template.hasResourceProperties("AWS::Lambda::Function", {
    Handler: "brief-index.handler",
    Timeout: 30,
    Environment: {
      Variables: Match.objectLike({
        GEMINI_SECRET_ARN: Match.anyValue(),
        GEMINI_BRIEF_MODEL: "gemini-2.5-flash",
        GEMINI_TTS_MODEL: "gemini-2.5-flash-preview-tts",
      }),
    },
  });

  const routes = Object.values(template.findResources("AWS::ApiGatewayV2::Route")) as Array<{
    Properties: Record<string, unknown>;
  }>;
  const find = (suffix: string) =>
    routes.find(
      (route) => route.Properties.RouteKey === `POST /v1/notebooks/{notebookId}/${suffix}`,
    );
  expect(find("brief")!.Properties.AuthorizerId).toEqual(find("close")!.Properties.AuthorizerId);
  expect(find("brief")!.Properties.Target).not.toEqual(find("close")!.Properties.Target);
});

test("keeps every log group for 14 days and points each function at its own", () => {
  const template = synthesizeTemplate();

  const groups = Object.entries(template.findResources("AWS::Logs::LogGroup"));
  const functions = Object.values(template.findResources("AWS::Lambda::Function")) as Array<{
    Properties: { LoggingConfig?: { LogGroup?: unknown } };
  }>;
  expect(functions).toHaveLength(8);
  expect(groups).toHaveLength(functions.length);
  for (const [, group] of groups) {
    expect((group as { Properties: { RetentionInDays: number } }).Properties.RetentionInDays).toBe(
      14,
    );
  }
  const used = functions.map((fn) => JSON.stringify(fn.Properties.LoggingConfig?.LogGroup));
  expect(new Set(used).size).toBe(functions.length);
  for (const [id] of groups) expect(used.join()).toContain(id);
});

test("sends alarms to one topic and subscribes only when an alert email is given", () => {
  const without = synthesizeTemplate();
  without.resourceCountIs("AWS::SNS::Topic", 1);
  without.resourceCountIs("AWS::SNS::Subscription", 0);

  const app = new cdk.App({ context: { alertEmail: "ops@example.invalid" } });
  const withEmail = Template.fromStack(new InfraStack(app, "EmailStack"));
  withEmail.resourceCountIs("AWS::SNS::Subscription", 1);
  withEmail.hasResourceProperties("AWS::SNS::Subscription", {
    Protocol: "email",
    Endpoint: "ops@example.invalid",
  });
});

test("alarms on each function's errors, API 4xx and API 5xx, all to the alerts topic", () => {
  const template = synthesizeTemplate();

  const alarms = Object.values(template.findResources("AWS::CloudWatch::Alarm")) as Array<{
    Properties: { AlarmActions: unknown[] } & Record<string, unknown>;
  }>;
  const topicId = Object.keys(template.findResources("AWS::SNS::Topic"))[0];
  // 8 function error alarms, API 4xx and 5xx, the 2 Mem0 erasure alarms and the drain heartbeat.
  expect(alarms).toHaveLength(13);
  for (const alarm of alarms) {
    expect(alarm.Properties.AlarmActions).toHaveLength(1);
    expect(alarm.Properties.AlarmActions[0]).toEqual({ Ref: topicId });
  }
  // The heartbeat is the one alarm on missing data (its own test); the rest are per 5 minutes.
  for (const alarm of alarms.filter((a) => a.Properties.MetricName !== "DrainHeartbeat")) {
    expect(alarm.Properties.AlarmActions).toHaveLength(1);
    expect(alarm.Properties.AlarmActions[0]).toEqual({ Ref: topicId });
    expect(alarm.Properties.Period).toBe(300);
    expect(alarm.Properties.EvaluationPeriods).toBe(1);
    expect(alarm.Properties.TreatMissingData).toBe("notBreaching");
    // never fires on a single failed request; one stuck or overdue Mem0 erasure is itself the incident
    if (alarm.Properties.Namespace !== "EchoInsights/Mem0") expect(alarm.Properties.Threshold).toBeGreaterThan(1);
  }
  const lambdaAlarms = alarms.filter((a) => a.Properties.Namespace === "AWS/Lambda");
  expect(lambdaAlarms).toHaveLength(8);
  for (const a of lambdaAlarms) {
    expect(a.Properties.MetricName).toBe("Errors");
    expect(a.Properties.Threshold).toBe(3);
  }
  template.hasResourceProperties("AWS::CloudWatch::Alarm", {
    Namespace: "AWS/ApiGateway",
    MetricName: "4xx",
    Threshold: 30,
  });
  template.hasResourceProperties("AWS::CloudWatch::Alarm", {
    Namespace: "AWS/ApiGateway",
    MetricName: "5xx",
    Threshold: 3,
  });
});

test("keeps management events for a year in a private, TLS-only, retained bucket", () => {
  const template = synthesizeTemplate();

  template.hasResourceProperties("AWS::CloudTrail::Trail", {
    IsLogging: true,
    IsMultiRegionTrail: true,
    EnableLogFileValidation: true,
  });
  template.hasResource("AWS::S3::Bucket", {
    DeletionPolicy: "Retain",
    Properties: {
      PublicAccessBlockConfiguration: Match.objectLike({
        BlockPublicAcls: true,
        RestrictPublicBuckets: true,
      }),
      LifecycleConfiguration: {
        Rules: [Match.objectLike({ ExpirationInDays: 365, Status: "Enabled" })],
      },
    },
  });
  template.hasResourceProperties("AWS::S3::BucketPolicy", {
    PolicyDocument: {
      Statement: Match.arrayWith([
        Match.objectLike({
          Effect: "Deny",
          Condition: { Bool: { "aws:SecureTransport": "false" } },
        }),
      ]),
    },
  });
});

test("exposes an authenticated Mem0 search route on its own function", () => {
  const template = synthesizeTemplate();

  const routes = Object.values(template.findResources("AWS::ApiGatewayV2::Route")) as Array<{
    Properties: Record<string, unknown>;
  }>;
  const search = routes.find((route) => route.Properties.RouteKey === "POST /v1/memory/search");
  const extraction = routes.find(
    (route) => route.Properties.RouteKey === "POST /v1/notebooks/{notebookId}/extractions",
  );
  expect(search).toBeDefined();
  expect(search!.Properties.AuthorizationType).toBe("CUSTOM");
  // The same single Supabase authorizer as extraction, but a different function behind it.
  expect(search!.Properties.AuthorizerId).toEqual(extraction!.Properties.AuthorizerId);
  expect(search!.Properties.Target).not.toEqual(extraction!.Properties.Target);

  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Searches the caller's Mem0 memories without exposing Gemini credentials",
    Handler: "index.handler",
    Timeout: 15,
    Environment: {
      Variables: Match.objectLike({
        MEM0_ENABLED: { Ref: "Mem0Enabled" },
        MEM0_DB_SECRET_ARN: Match.anyValue(),
        GEMINI_SECRET_ARN: Match.anyValue(),
      }),
    },
  });
});

test("runs Mem0 in the extraction function only when the flag is on, off by default", () => {
  const template = synthesizeTemplate();

  template.hasParameter("Mem0Enabled", { Type: "String", Default: "false", AllowedValues: ["true", "false"] });
  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Extracts validated graph patches without exposing Gemini credentials",
    Handler: "index.handler",
    Environment: {
      Variables: Match.objectLike({
        MEM0_ENABLED: { Ref: "Mem0Enabled" },
        MEM0_DB_SECRET_ARN: Match.anyValue(),
      }),
    },
  });
  // The connection string lives in a retained secret with no value in the template.
  template.hasResource("AWS::SecretsManager::Secret", {
    DeletionPolicy: "Retain",
    Properties: { Name: "echo-insights/mem0-db-connection" },
  });
  const secrets = Object.values(template.findResources("AWS::SecretsManager::Secret"));
  for (const secret of secrets) expect(secret).not.toHaveProperty("Properties.SecretString");
});

test("every Mem0 function runs with mem0ai's PostHog telemetry off", () => {
  const template = synthesizeTemplate();
  const functions = Object.values(template.findResources("AWS::Lambda::Function")) as Array<{
    Properties: { Environment?: { Variables?: Record<string, unknown> } };
  }>;
  const mem0Functions = functions.filter((fn) => fn.Properties.Environment?.Variables?.MEM0_ENABLED !== undefined);
  expect(mem0Functions.length).toBeGreaterThanOrEqual(4);
  for (const fn of mem0Functions) expect(fn.Properties.Environment!.Variables!.MEM0_TELEMETRY).toBe("false");
});

test("alarms when a Mem0 erasure is stuck at its attempt cap or open longer than 15 minutes", () => {
  const template = synthesizeTemplate();
  for (const metric of ["ErasuresStuck", "ErasuresOverdue"]) {
    template.hasResourceProperties("AWS::CloudWatch::Alarm", {
      Namespace: "EchoInsights/Mem0",
      MetricName: metric,
      Threshold: 1,
      ComparisonOperator: "GreaterThanOrEqualToThreshold",
      AlarmActions: Match.anyValue(),
    });
  }
});

test("the search function connects as the read-only Mem0 role, with its own secret", () => {
  const template = synthesizeTemplate();
  const secrets = template.findResources("AWS::SecretsManager::Secret");
  const idOf = (name: string) =>
    Object.entries(secrets).find(([, r]) => (r as { Properties: { Name: string } }).Properties.Name === name)![0];
  const writer = idOf("echo-insights/mem0-db-connection");
  const reader = idOf("echo-insights/mem0-ro-connection");
  template.hasResource("AWS::SecretsManager::Secret", {
    DeletionPolicy: "Retain",
    Properties: { Name: "echo-insights/mem0-ro-connection" },
  });

  const functions = template.findResources("AWS::Lambda::Function") as Record<
    string,
    { Properties: { Description: string; Role: { "Fn::GetAtt": [string, string] }; Environment: { Variables: Record<string, unknown> } } }
  >;
  const fn = (description: string) => Object.values(functions).find((f) => f.Properties.Description === description)!;
  const search = fn("Searches the caller's Mem0 memories without exposing Gemini credentials");
  const extractor = fn("Extracts validated graph patches without exposing Gemini credentials");
  expect(search.Properties.Environment.Variables.MEM0_DB_SECRET_ARN).toEqual({ Ref: reader });
  expect(extractor.Properties.Environment.Variables.MEM0_DB_SECRET_ARN).toEqual({ Ref: writer });

  // The search function's role can read the read-only secret and never the writer's.
  const searchRole = search.Properties.Role["Fn::GetAtt"][0];
  const policies = Object.values(template.findResources("AWS::IAM::Policy")) as Array<{
    Properties: { Roles: Array<{ Ref: string }>; PolicyDocument: unknown };
  }>;
  const searchPolicy = JSON.stringify(policies.filter((p) => p.Properties.Roles.some((r) => r.Ref === searchRole)));
  expect(searchPolicy).toContain(reader);
  expect(searchPolicy).not.toContain(writer);
});

test("GET /v1/memory/export is user-authorized and served by the read-only search function", () => {
  const template = synthesizeTemplate();
  const routes = Object.values(template.findResources("AWS::ApiGatewayV2::Route")) as Array<{
    Properties: Record<string, unknown>;
  }>;
  const exportRoute = routes.find((r) => r.Properties.RouteKey === "GET /v1/memory/export");
  const search = routes.find((r) => r.Properties.RouteKey === "POST /v1/memory/search");
  expect(exportRoute).toBeDefined();
  expect(exportRoute!.Properties.AuthorizationType).toBe("CUSTOM");
  expect(exportRoute!.Properties.AuthorizerId).toEqual(search!.Properties.AuthorizerId);
  const integrations = template.findResources("AWS::ApiGatewayV2::Integration") as Record<
    string, { Properties: { IntegrationUri: unknown } }
  >;
  const uriOf = (route: { Properties: Record<string, unknown> }) =>
    integrations[String((route.Properties.Target as { "Fn::Join": [string, unknown[]] })["Fn::Join"][1][1] as unknown as string)
      .replace(/^.*?([A-Za-z0-9]+)$/, "$1")]?.Properties.IntegrationUri;
  expect(JSON.stringify(uriOf(exportRoute!))).toEqual(JSON.stringify(uriOf(search!)));
});

test("a missing Mem0 drain heartbeat alarms (treat missing data as breaching), only with Mem0 on", () => {
  const template = synthesizeTemplate();
  const alarms = Object.values(template.findResources("AWS::CloudWatch::Alarm")) as Array<{
    Condition?: string;
    Properties: Record<string, unknown>;
  }>;
  const heartbeat = alarms.filter((a) => a.Properties.MetricName === "DrainHeartbeat");
  expect(heartbeat).toHaveLength(1);
  expect(heartbeat[0].Properties).toMatchObject({
    Namespace: "EchoInsights/Mem0",
    Statistic: "Sum",
    Period: 1800,
    Threshold: 1,
    ComparisonOperator: "LessThanThreshold",
    TreatMissingData: "breaching",
  });
  expect(heartbeat[0].Condition).toBeDefined();
  // The two erasure alarms stay as they were.
  for (const metric of ["ErasuresStuck", "ErasuresOverdue"]) {
    const [alarm] = alarms.filter((a) => a.Properties.MetricName === metric);
    expect(alarm.Properties).toMatchObject({ Threshold: 1, TreatMissingData: "notBreaching", Period: 300 });
  }
});

test("exposes a user-authorized backfill route and a secret-authenticated erase route", () => {
  const template = synthesizeTemplate();
  const routes = Object.values(template.findResources("AWS::ApiGatewayV2::Route")) as Array<{
    Properties: Record<string, unknown>;
  }>;
  const find = (key: string) => routes.find((route) => route.Properties.RouteKey === key);
  const extraction = find("POST /v1/notebooks/{notebookId}/extractions")!;
  const backfill = find("POST /v1/memory/backfill")!;
  const erase = find("POST /v1/memory/erase")!;

  expect(backfill.Properties.AuthorizationType).toBe("CUSTOM");
  expect(backfill.Properties.AuthorizerId).toEqual(extraction.Properties.AuthorizerId);
  expect(backfill.Properties.Target).not.toEqual(extraction.Properties.Target);
  // The erase route has no user authorizer; the function checks x-internal-secret itself.
  expect(erase.Properties.AuthorizationType).toBe("NONE");
  expect(erase.Properties).not.toHaveProperty("AuthorizerId");

  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Erases queued Mem0 memories for deleted users, notebooks, entries and forgotten people",
    Timeout: 29,
    Environment: {
      Variables: Match.objectLike({
        MEM0_ENABLED: { Ref: "Mem0Enabled" },
        MEM0_DB_SECRET_ARN: Match.anyValue(),
        MEM0_ERASE_SECRET_ARN: Match.anyValue(),
        SUPABASE_SERVICE_KEY_SECRET_ARN: Match.anyValue(),
      }),
    },
  });
  template.hasResourceProperties("AWS::Lambda::Function", {
    Description: "Adds a user's pseudonymized journal entries to Mem0 after the forget redaction",
    Timeout: 29,
    Environment: { Variables: Match.objectLike({ MEM0_ENABLED: { Ref: "Mem0Enabled" } }) },
  });

  // Only the erase function is given the service-role key and the erase secret.
  const withKey = Object.values(template.findResources("AWS::Lambda::Function")).filter((fn) =>
    JSON.stringify((fn as { Properties: unknown }).Properties).includes("SUPABASE_SERVICE_KEY_SECRET_ARN"),
  );
  expect(withKey).toHaveLength(1);
  template.hasResource("AWS::SecretsManager::Secret", {
    DeletionPolicy: "Retain",
    Properties: { Name: "echo-insights/mem0-erase-secret" },
  });
  template.hasResource("AWS::SecretsManager::Secret", {
    DeletionPolicy: "Retain",
    Properties: { Name: "echo-insights/supabase-service-role-key" },
  });
});
