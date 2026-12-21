import * as cdk from "aws-cdk-lib/core";
import * as apigatewayv2 from "aws-cdk-lib/aws-apigatewayv2";
import * as authorizers from "aws-cdk-lib/aws-apigatewayv2-authorizers";
import * as integrations from "aws-cdk-lib/aws-apigatewayv2-integrations";
import * as dynamodb from "aws-cdk-lib/aws-dynamodb";
import * as cloudtrail from "aws-cdk-lib/aws-cloudtrail";
import * as cloudwatch from "aws-cdk-lib/aws-cloudwatch";
import * as cloudwatchActions from "aws-cdk-lib/aws-cloudwatch-actions";
import * as lambda from "aws-cdk-lib/aws-lambda";
import * as nodejs from "aws-cdk-lib/aws-lambda-nodejs";
import * as logs from "aws-cdk-lib/aws-logs";
import * as s3 from "aws-cdk-lib/aws-s3";
import * as secretsmanager from "aws-cdk-lib/aws-secretsmanager";
import * as sns from "aws-cdk-lib/aws-sns";
import * as subscriptions from "aws-cdk-lib/aws-sns-subscriptions";
import { Construct } from "constructs";
import * as fs from "node:fs";
import * as path from "node:path";

const lambdaDirectory = path.join(__dirname, "..", "lambda");
const infraDirectory = path.join(__dirname, "..");

// mem0ai loads its many storage/LLM backends with lazy import() of optional peers we do not install.
// Only pg and @google/genai are used (pgvector + Gemini), so every other peer stays external and is
// never loaded.
function mem0ExternalModules(): string[] {
  const manifest = JSON.parse(
    fs.readFileSync(path.join(infraDirectory, "node_modules", "mem0ai", "package.json"), "utf8"),
  );
  // Kept in the bundle: pg and @google/genai (used), and better-sqlite3, which
  // mem0ai imports statically even with history disabled. Its native addon is
  // only loaded when a Database is opened, which never happens here, so the JS
  // alone is enough; marking it external made every Mem0 Lambda fail at start.
  const bundled = new Set(["pg", "@google/genai", "better-sqlite3"]);
  const unused = Object.keys(manifest.peerDependencies ?? {}).filter((name) => !bundled.has(name));
  return ["@aws-sdk/*", ...unused];
}

export class InfraStack extends cdk.Stack {
  constructor(scope: Construct, id: string, props?: cdk.StackProps) {
    super(scope, id, props);

    const geminiApiKey = new secretsmanager.Secret(this, "GeminiApiKey", {
      secretName: "echo-insights/gemini-api-key",
      description: "Permanent Gemini credential used only by server-side workloads",
    });
    geminiApiKey.applyRemovalPolicy(cdk.RemovalPolicy.RETAIN);

    const supabaseUrl = new cdk.CfnParameter(this, "SupabaseUrl", {
      type: "String",
      description: "Public URL of the Supabase project",
      allowedPattern: "https://[A-Za-z0-9.-]+\\.supabase\\.co/?",
    });
    const supabasePublishableKey = new cdk.CfnParameter(this, "SupabasePublishableKey", {
      type: "String",
      description: "Public Supabase key used with each user's access token",
      noEcho: true,
    });
    const webOrigin = new cdk.CfnParameter(this, "WebOrigin", {
      type: "String",
      description: "Optional web origin; leave empty for a native-only deployment",
      allowedPattern: "^$|https?://[^/]+",
      default: "",
    });
    const hasWebOrigin = new cdk.CfnCondition(this, "HasWebOrigin", {
      expression: cdk.Fn.conditionNot(cdk.Fn.conditionEquals(webOrigin.valueAsString, "")),
    });
    // Accounts with a low Lambda concurrency quota cannot reserve capacity,
    // so the reservation is opt-in.
    const workerReservedConcurrency = new cdk.CfnParameter(this, "WorkerReservedConcurrency", {
      type: "Number",
      description: "Reservation per worker; zero uses account shared concurrency",
      default: 0,
      minValue: 0,
    });
    const hasWorkerReservation = new cdk.CfnCondition(this, "HasWorkerReservation", {
      expression: cdk.Fn.conditionNot(
        cdk.Fn.conditionEquals(workerReservedConcurrency.valueAsNumber, 0),
      ),
    });
    const reserveConcurrency = (fn: lambda.Function) => {
      (fn.node.defaultChild as lambda.CfnFunction).reservedConcurrentExecutions =
        cdk.Token.asNumber(
          cdk.Fn.conditionIf(
            hasWorkerReservation.logicalId,
            workerReservedConcurrency.valueAsNumber,
            cdk.Aws.NO_VALUE,
          ),
        );
    };

    const sharedEnvironment = {
      SUPABASE_URL: supabaseUrl.valueAsString,
      SUPABASE_PUBLISHABLE_KEY: supabasePublishableKey.valueAsString,
    };
    const commonFunctionProperties = {
      runtime: lambda.Runtime.NODEJS_22_X,
      architecture: lambda.Architecture.ARM_64,
      memorySize: 256,
      timeout: cdk.Duration.seconds(10),
      loggingFormat: lambda.LoggingFormat.JSON,
    };

    // Every function writes to a log group we own, kept 14 days (LM-44).
    // Without one, Lambda makes a group that never expires.
    const logGroupFor = (name: string) =>
      new logs.LogGroup(this, `${name}Logs`, {
        retention: logs.RetentionDays.TWO_WEEKS,
        removalPolicy: cdk.RemovalPolicy.DESTROY,
      });

    const supabaseAuthorizer = new lambda.Function(this, "SupabaseAuthorizerFunction", {
      ...commonFunctionProperties,
      logGroup: logGroupFor("SupabaseAuthorizerFunction"),
      description: "Validates Supabase user access tokens for Echo Insights",
      handler: "index.handler",
      code: lambda.Code.fromAsset(path.join(lambdaDirectory, "supabase-authorizer")),
      environment: sharedEnvironment,
    });

    const liveSessionBroker = new lambda.Function(this, "LiveSessionBrokerFunction", {
      ...commonFunctionProperties,
      logGroup: logGroupFor("LiveSessionBrokerFunction"),
      description: "Issues short-lived, constrained Gemini Live credentials",
      handler: "index.handler",
      code: lambda.Code.fromAsset(path.join(lambdaDirectory, "live-session")),
      environment: {
        ...sharedEnvironment,
        GEMINI_SECRET_ARN: geminiApiKey.secretArn,
        GEMINI_LIVE_MODEL: "gemini-3.1-flash-live-preview",
        LIVE_SESSION_START_WINDOW_SECONDS: "600",
      },
    });
    reserveConcurrency(liveSessionBroker);
    geminiApiKey.grantRead(liveSessionBroker);

    const extractionCache = new dynamodb.Table(this, "GraphExtractionCache", {
      partitionKey: { name: "id", type: dynamodb.AttributeType.STRING },
      billingMode: dynamodb.BillingMode.PAY_PER_REQUEST,
      encryption: dynamodb.TableEncryption.AWS_MANAGED,
      timeToLiveAttribute: "expiresAt",
      removalPolicy: cdk.RemovalPolicy.RETAIN,
    });

    // Mem0 (MP-02/MP-03): second memory, off until Mem0Enabled=true. The secret holds the Postgres
    // connection string of a dedicated role (search_path `mem0, extensions`; see mem0-runtime.mjs).
    // Fill it by hand: aws secretsmanager put-secret-value --secret-id echo-insights/mem0-db-connection ...
    const mem0Enabled = new cdk.CfnParameter(this, "Mem0Enabled", {
      type: "String",
      description: "true to shadow-write extracted turns to Mem0 and serve /v1/memory/search",
      allowedValues: ["true", "false"],
      default: "false",
    });
    const mem0DbSecret = new secretsmanager.Secret(this, "Mem0DbConnection", {
      secretName: "echo-insights/mem0-db-connection",
      description: "Postgres connection string for the Mem0 pgvector store (dedicated role)",
    });
    mem0DbSecret.applyRemovalPolicy(cdk.RemovalPolicy.RETAIN);
    // The search route reads Mem0 only: it connects as mem0_ro (SELECT on mem0's tables, 5 s statements,
    // 10 connections; migration 20261219400000) with its own secret, never the writer's.
    const mem0RoSecret = new secretsmanager.Secret(this, "Mem0RoConnection", {
      secretName: "echo-insights/mem0-ro-connection",
      description: "Postgres connection string of the read-only Mem0 role (mem0_ro), for the search route",
    });
    mem0RoSecret.applyRemovalPolicy(cdk.RemovalPolicy.RETAIN);
    // Erasure drain (POST /v1/memory/erase, no user authorizer): pg_net/pg_cron call it with this shared
    // secret in x-internal-secret, and it reads the queue with the Supabase service-role key. Both secrets
    // are filled by hand (placeholders only here), retained, and read by the erase function alone.
    const mem0EraseSecret = new secretsmanager.Secret(this, "Mem0EraseSecret", {
      secretName: "echo-insights/mem0-erase-secret",
      description: "Shared secret the database sends in x-internal-secret to drain the Mem0 erasure queue",
    });
    mem0EraseSecret.applyRemovalPolicy(cdk.RemovalPolicy.RETAIN);
    const supabaseServiceKey = new secretsmanager.Secret(this, "SupabaseServiceRoleKey", {
      secretName: "echo-insights/supabase-service-role-key",
      description: "Supabase service-role key used only to claim and finish Mem0 erasures",
    });
    supabaseServiceKey.applyRemovalPolicy(cdk.RemovalPolicy.RETAIN);
    const mem0Environment = {
      MEM0_ENABLED: mem0Enabled.valueAsString,
      MEM0_DB_SECRET_ARN: mem0DbSecret.secretArn,
      // mem0ai posts usage events to PostHog unless this is "false" (also set in mem0-guard.mjs).
      MEM0_TELEMETRY: "false",
    };
    // Same bundle settings for both entries: ESM output with a require shim for CommonJS dependencies.
    const mem0Bundling = (): nodejs.BundlingOptions => ({
      format: nodejs.OutputFormat.ESM,
      target: "node22",
      externalModules: mem0ExternalModules(),
      banner:
        "import { createRequire as __createRequire } from 'node:module';const require = __createRequire(import.meta.url);",
    });
    const mem0FunctionProperties = {
      ...commonFunctionProperties,
      memorySize: 512,
      projectRoot: infraDirectory,
      depsLockFilePath: path.join(infraDirectory, "package-lock.json"),
    };

    const graphExtractor = new nodejs.NodejsFunction(this, "GraphExtractorFunction", {
      ...mem0FunctionProperties,
      logGroup: logGroupFor("GraphExtractorFunction"),
      description: "Extracts validated graph patches without exposing Gemini credentials",
      handler: "handler",
      entry: path.join(lambdaDirectory, "extract-graph", "index.mjs"),
      bundling: mem0Bundling(),
      timeout: cdk.Duration.seconds(30),
      environment: {
        ...sharedEnvironment,
        ...mem0Environment,
        GEMINI_SECRET_ARN: geminiApiKey.secretArn,
        GEMINI_EXTRACTION_MODEL: "gemini-2.5-flash",
        EXTRACTION_CACHE_TABLE_NAME: extractionCache.tableName,
      },
    });
    reserveConcurrency(graphExtractor);
    geminiApiKey.grantRead(graphExtractor);
    mem0DbSecret.grantRead(graphExtractor);
    extractionCache.grantReadWriteData(graphExtractor);

    // POST /v1/memory/search: the caller's own Mem0 memories (same code directory as the extractor).
    const memorySearch = new nodejs.NodejsFunction(this, "MemorySearchFunction", {
      ...mem0FunctionProperties,
      logGroup: logGroupFor("MemorySearchFunction"),
      description: "Searches the caller's Mem0 memories without exposing Gemini credentials",
      handler: "handler",
      entry: path.join(lambdaDirectory, "extract-graph", "memory-search-index.mjs"),
      bundling: mem0Bundling(),
      timeout: cdk.Duration.seconds(15),
      environment: {
        ...sharedEnvironment,
        ...mem0Environment,
        MEM0_DB_SECRET_ARN: mem0RoSecret.secretArn,
        GEMINI_SECRET_ARN: geminiApiKey.secretArn,
      },
    });
    reserveConcurrency(memorySearch);
    geminiApiKey.grantRead(memorySearch);
    mem0RoSecret.grantRead(memorySearch);

    // POST /v1/memory/erase: drains public.mem0_erasures (secret-authenticated, not a user route).
    // API Gateway cuts a request at 30 s, so the function's own budget ends before that.
    const memoryErase = new nodejs.NodejsFunction(this, "MemoryEraseFunction", {
      ...mem0FunctionProperties,
      logGroup: logGroupFor("MemoryEraseFunction"),
      description: "Erases queued Mem0 memories for deleted users, notebooks, entries and forgotten people",
      handler: "handler",
      entry: path.join(lambdaDirectory, "extract-graph", "memory-erase-index.mjs"),
      bundling: mem0Bundling(),
      timeout: cdk.Duration.seconds(29),
      environment: {
        ...sharedEnvironment,
        ...mem0Environment,
        GEMINI_SECRET_ARN: geminiApiKey.secretArn,
        MEM0_ERASE_SECRET_ARN: mem0EraseSecret.secretArn,
        SUPABASE_SERVICE_KEY_SECRET_ARN: supabaseServiceKey.secretArn,
      },
    });
    reserveConcurrency(memoryErase);
    geminiApiKey.grantRead(memoryErase);
    mem0DbSecret.grantRead(memoryErase);
    mem0EraseSecret.grantRead(memoryErase);
    supabaseServiceKey.grantRead(memoryErase);

    // POST /v1/memory/backfill: the device's pseudonymized journal into Mem0 (user authorizer).
    const memoryBackfill = new nodejs.NodejsFunction(this, "MemoryBackfillFunction", {
      ...mem0FunctionProperties,
      logGroup: logGroupFor("MemoryBackfillFunction"),
      description: "Adds a user's pseudonymized journal entries to Mem0 after the forget redaction",
      handler: "handler",
      entry: path.join(lambdaDirectory, "extract-graph", "memory-backfill-index.mjs"),
      bundling: mem0Bundling(),
      timeout: cdk.Duration.seconds(29),
      environment: {
        ...sharedEnvironment,
        ...mem0Environment,
        GEMINI_SECRET_ARN: geminiApiKey.secretArn,
      },
    });
    reserveConcurrency(memoryBackfill);
    geminiApiKey.grantRead(memoryBackfill);
    mem0DbSecret.grantRead(memoryBackfill);

    // Writes the card a conversation ends with (session_cards). Reads and
    // writes Supabase only with the caller's token, so it needs no table.
    const sessionCloser = new lambda.Function(this, "SessionCloserFunction", {
      ...commonFunctionProperties,
      logGroup: logGroupFor("SessionCloserFunction"),
      description: "Writes the closing card for a conversation without exposing Gemini credentials",
      handler: "index.handler",
      code: lambda.Code.fromAsset(path.join(lambdaDirectory, "close-session")),
      timeout: cdk.Duration.seconds(30),
      environment: {
        ...sharedEnvironment,
        GEMINI_SECRET_ARN: geminiApiKey.secretArn,
        GEMINI_CARD_MODEL: "gemini-2.5-flash",
      },
    });
    reserveConcurrency(sessionCloser);
    geminiApiKey.grantRead(sessionCloser);

    // Writes the next session's opening (a brief and its spoken line) into
    // session_briefs. Same code directory as the closer; separate function so
    // the closing card never waits on text-to-speech.
    const sessionBriefWriter = new lambda.Function(this, "SessionBriefFunction", {
      ...commonFunctionProperties,
      logGroup: logGroupFor("SessionBriefFunction"),
      description:
        "Writes the next session's opening brief and audio without exposing Gemini credentials",
      handler: "brief-index.handler",
      code: lambda.Code.fromAsset(path.join(lambdaDirectory, "close-session")),
      timeout: cdk.Duration.seconds(30),
      environment: {
        ...sharedEnvironment,
        GEMINI_SECRET_ARN: geminiApiKey.secretArn,
        GEMINI_BRIEF_MODEL: "gemini-2.5-flash",
        GEMINI_TTS_MODEL: "gemini-2.5-flash-preview-tts",
      },
    });
    reserveConcurrency(sessionBriefWriter);
    geminiApiKey.grantRead(sessionBriefWriter);

    const api = new apigatewayv2.HttpApi(this, "NotebookRuntimeApi", {
      apiName: "echo-insights-notebook-runtime",
      description: "Authenticated runtime routes for Echo Insights",
      createDefaultStage: false,
      corsPreflight: {
        allowOrigins: [webOrigin.valueAsString],
        allowHeaders: ["authorization", "content-type"],
        allowMethods: [apigatewayv2.CorsHttpMethod.OPTIONS, apigatewayv2.CorsHttpMethod.POST],
        maxAge: cdk.Duration.hours(1),
      },
    });
    // CORS only for a web deployment; the native app doesn't need it.
    (api.node.defaultChild as apigatewayv2.CfnApi).addPropertyOverride("CorsConfiguration", {
      "Fn::If": [
        hasWebOrigin.logicalId,
        {
          AllowHeaders: ["authorization", "content-type"],
          AllowMethods: ["OPTIONS", "POST"],
          AllowOrigins: [webOrigin.valueAsString],
          MaxAge: 3600,
        },
        { Ref: "AWS::NoValue" },
      ],
    });

    const authorizer = new authorizers.HttpLambdaAuthorizer(
      "SupabaseAuthorizer",
      supabaseAuthorizer,
      {
        responseTypes: [authorizers.HttpLambdaResponseType.SIMPLE],
        // Cached per Authorization header (the identity source), so a call
        // within 5 minutes of another with the same token skips the
        // authorizer's Supabase round trip (~0.5-1 s). The answer is the same
        // for every route. Data access still needs an unexpired token: each
        // Lambda forwards it to Supabase, where RLS checks it. A token signed
        // out of Supabase can still pass here for up to 5 minutes. Denials
        // are cached too, so the authorizer throws (500, not cached) when
        // Supabase can't answer rather than denying a valid token.
        resultsCacheTtl: cdk.Duration.minutes(5),
      },
    );

    const liveSessionIntegration = new integrations.HttpLambdaIntegration(
      "LiveSessionIntegration",
      liveSessionBroker,
    );

    const routes: apigatewayv2.HttpRoute[] = [];
    routes.push(
      ...api.addRoutes({
        path: "/v1/notebooks/{notebookId}/live-sessions",
        methods: [apigatewayv2.HttpMethod.POST],
        authorizer,
        integration: liveSessionIntegration,
      }),
    );

    // User-scoped: lets a signed-in client hold a token before any notebook opens.
    routes.push(
      ...api.addRoutes({
        path: "/v1/live-sessions",
        methods: [apigatewayv2.HttpMethod.POST],
        authorizer,
        integration: liveSessionIntegration,
      }),
    );

    routes.push(
      ...api.addRoutes({
        path: "/v1/notebooks/{notebookId}/extractions",
        methods: [apigatewayv2.HttpMethod.POST],
        authorizer,
        integration: new integrations.HttpLambdaIntegration(
          "GraphExtractionIntegration",
          graphExtractor,
        ),
      }),
    );

    routes.push(
      ...api.addRoutes({
        path: "/v1/memory/search",
        methods: [apigatewayv2.HttpMethod.POST],
        authorizer,
        integration: new integrations.HttpLambdaIntegration(
          "MemorySearchIntegration",
          memorySearch,
        ),
      }),
    );

    // GET /v1/memory/export: the caller's Mem0 memories for "Export my journal", served by the read-only
    // search function (mem0_ro).
    routes.push(
      ...api.addRoutes({
        path: "/v1/memory/export",
        methods: [apigatewayv2.HttpMethod.GET],
        authorizer,
        integration: new integrations.HttpLambdaIntegration(
          "MemoryExportIntegration",
          memorySearch,
        ),
      }),
    );

    routes.push(
      ...api.addRoutes({
        path: "/v1/memory/backfill",
        methods: [apigatewayv2.HttpMethod.POST],
        authorizer,
        integration: new integrations.HttpLambdaIntegration(
          "MemoryBackfillIntegration",
          memoryBackfill,
        ),
      }),
    );

    // No user authorizer: the caller is the database (pg_net / pg_cron), proven by x-internal-secret,
    // which the function checks in constant time before claiming anything.
    routes.push(
      ...api.addRoutes({
        path: "/v1/memory/erase",
        methods: [apigatewayv2.HttpMethod.POST],
        integration: new integrations.HttpLambdaIntegration("MemoryEraseIntegration", memoryErase),
      }),
    );

    routes.push(
      ...api.addRoutes({
        path: "/v1/notebooks/{notebookId}/close",
        methods: [apigatewayv2.HttpMethod.POST],
        authorizer,
        integration: new integrations.HttpLambdaIntegration(
          "SessionCloseIntegration",
          sessionCloser,
        ),
      }),
    );

    routes.push(
      ...api.addRoutes({
        path: "/v1/notebooks/{notebookId}/brief",
        methods: [apigatewayv2.HttpMethod.POST],
        authorizer,
        integration: new integrations.HttpLambdaIntegration(
          "SessionBriefIntegration",
          sessionBriefWriter,
        ),
      }),
    );

    const stage = new apigatewayv2.HttpStage(this, "DefaultStage", {
      httpApi: api,
      stageName: "$default",
      autoDeploy: true,
      detailedMetricsEnabled: true,
      // LM-46: the default (unchanged) applies to every route; the
      // model-backed routes below get their own. API Gateway counts these per route across all
      // callers, not per user, so they cap total load (and Gemini spend), and
      // sit well above one user's use (close-session fires about every 20 s).
      throttle: {
        burstLimit: 20,
        rateLimit: 10,
      },
    });
    const routeThrottle = { ThrottlingBurstLimit: 40, ThrottlingRateLimit: 20 };
    (stage.node.defaultChild as apigatewayv2.CfnStage).routeSettings = {
      "POST /v1/live-sessions": routeThrottle,
      "POST /v1/notebooks/{notebookId}/live-sessions": routeThrottle,
      "POST /v1/notebooks/{notebookId}/extractions": routeThrottle,
      "POST /v1/memory/search": routeThrottle,
      "GET /v1/memory/export": { ThrottlingBurstLimit: 5, ThrottlingRateLimit: 1 },
      // Backfill adds several Gemini calls per entry; the erase drain is one caller, a call a minute.
      "POST /v1/memory/backfill": { ThrottlingBurstLimit: 10, ThrottlingRateLimit: 3 },
      "POST /v1/memory/erase": { ThrottlingBurstLimit: 5, ThrottlingRateLimit: 2 },
      "POST /v1/notebooks/{notebookId}/close": routeThrottle,
      "POST /v1/notebooks/{notebookId}/brief": routeThrottle,
    };
    // routeSettings names routes by key, so on a new stack they must exist
    // first; otherwise CloudFormation fails with "Unable to find Route by key".
    stage.node.addDependency(...routes);

    // Alerts (LM-54). Thresholds are per 5 minutes and sized so one failed
    // request never pages; see docs/security/incident-response.md.
    // The address is never in the repo: pass `-c alertEmail=you@example.com`
    // at deploy time. Without it the topic exists but has no subscriber.
    const alerts = new sns.Topic(this, "AlertsTopic", {
      displayName: "Lumen security and reliability alerts",
    });
    const alertEmail = this.node.tryGetContext("alertEmail");
    if (typeof alertEmail === "string" && alertEmail.trim() !== "") {
      alerts.addSubscription(new subscriptions.EmailSubscription(alertEmail.trim()));
    } else {
      cdk.Annotations.of(this).addWarning(
        "No alertEmail context value: the alerts topic has no subscriber. Deploy with -c alertEmail=<address>.",
      );
    }
    const alertAction = new cloudwatchActions.SnsAction(alerts);
    const addAlarm = (
      id: string,
      description: string,
      metric: cloudwatch.IMetric,
      threshold: number,
    ) => {
      const alarm = new cloudwatch.Alarm(this, id, {
        alarmDescription: description,
        metric,
        threshold,
        evaluationPeriods: 1,
        comparisonOperator: cloudwatch.ComparisonOperator.GREATER_THAN_OR_EQUAL_TO_THRESHOLD,
        treatMissingData: cloudwatch.TreatMissingData.NOT_BREACHING,
      });
      alarm.addAlarmAction(alertAction);
    };
    const fiveMinutes = cdk.Duration.minutes(5);

    // 3 or more errors from one function in 5 minutes.
    const functionsToWatch: Array<[string, lambda.Function]> = [
      ["SupabaseAuthorizer", supabaseAuthorizer],
      ["LiveSessionBroker", liveSessionBroker],
      ["GraphExtractor", graphExtractor],
      ["MemorySearch", memorySearch],
      ["MemoryErase", memoryErase],
      ["MemoryBackfill", memoryBackfill],
      ["SessionCloser", sessionCloser],
      ["SessionBriefWriter", sessionBriefWriter],
    ];
    for (const [name, fn] of functionsToWatch) {
      addAlarm(
        `${name}ErrorsAlarm`,
        `${name} had 3 or more Lambda errors in 5 minutes`,
        fn.metricErrors({ period: fiveMinutes, statistic: "Sum" }),
        3,
      );
    }
    // Mem0 erasures (MP-04): every drain of the queue reports, as metrics, the rows stuck at the attempt
    // cap (re-armed every 6 hours, never dropped) and the rows open longer than 15 minutes. Either one
    // means a deleted or forgotten person's notes are still in Mem0 and Mem0 recall is off for that user.
    const mem0Metric = (metricName: string) =>
      new cloudwatch.Metric({ namespace: "EchoInsights/Mem0", metricName, period: fiveMinutes, statistic: "Maximum" });
    addAlarm(
      "Mem0ErasureStuckAlarm",
      "A Mem0 erasure failed 10 times: notes a user deleted or forgot are still stored (re-armed every 6 hours)",
      mem0Metric("ErasuresStuck"),
      1,
    );
    addAlarm(
      "Mem0ErasureOverdueAlarm",
      "A Mem0 erasure has been open for more than 15 minutes",
      mem0Metric("ErasuresOverdue"),
      1,
    );
    // Heartbeat: pg_cron wakes the drain every 15 minutes even with an empty queue, and every run reports
    // DrainHeartbeat. Fewer than 1 in 30 minutes, or no data at all, means the database no longer reaches
    // the drain, so the two alarms above would stay silent. Only when Mem0 is on.
    const mem0On = new cdk.CfnCondition(this, "Mem0On", {
      expression: cdk.Fn.conditionEquals(mem0Enabled.valueAsString, "true"),
    });
    const heartbeatAlarm = new cloudwatch.Alarm(this, "Mem0DrainHeartbeatAlarm", {
      alarmDescription:
        "The Mem0 erase drain has not run for 30 minutes: erasures are not being drained or alarmed (check pg_cron, pg_net and the erase secret)",
      metric: new cloudwatch.Metric({
        namespace: "EchoInsights/Mem0",
        metricName: "DrainHeartbeat",
        period: cdk.Duration.minutes(30),
        statistic: "Sum",
      }),
      threshold: 1,
      evaluationPeriods: 1,
      comparisonOperator: cloudwatch.ComparisonOperator.LESS_THAN_THRESHOLD,
      treatMissingData: cloudwatch.TreatMissingData.BREACHING,
    });
    heartbeatAlarm.addAlarmAction(alertAction);
    (heartbeatAlarm.node.defaultChild as cloudwatch.CfnAlarm).cfnOptions.condition = mem0On;
    // The authorizer logs no denials (an unauthorized token is a normal
    // answer), so a spike in sign-in failures shows as client errors at the
    // API: 30 or more 4xx in 5 minutes (includes throttling and bad input).
    addAlarm(
      "ApiClientErrorSpikeAlarm",
      "30 or more API 4xx responses in 5 minutes: failed sign-ins, probing or throttling",
      stage.metricClientError({ period: fiveMinutes, statistic: "Sum" }),
      30,
    );
    addAlarm(
      "ApiServerErrorsAlarm",
      "3 or more API 5xx responses in 5 minutes",
      stage.metricServerError({ period: fiveMinutes, statistic: "Sum" }),
      3,
    );

    // Management events (console sign-ins, IAM changes, GetSecretValue) kept
    // for a year; Event history alone keeps 90 days. Private, TLS-only bucket.
    const trailBucket = new s3.Bucket(this, "AuditTrailBucket", {
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      encryption: s3.BucketEncryption.S3_MANAGED,
      enforceSSL: true,
      removalPolicy: cdk.RemovalPolicy.RETAIN,
      lifecycleRules: [{ expiration: cdk.Duration.days(365) }],
    });
    new cloudtrail.Trail(this, "AuditTrail", {
      bucket: trailBucket,
      isMultiRegionTrail: true,
      includeGlobalServiceEvents: true,
      enableFileValidation: true,
      managementEvents: cloudtrail.ReadWriteType.ALL,
    });

    new cdk.CfnOutput(this, "NotebookRuntimeUrl", {
      description: "Base URL used by the web and mobile Notebook Runtime adapters",
      value: stage.url,
    });
  }
}
