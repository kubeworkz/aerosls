# AeroSLS Benefits and Use Cases — Internal Concept Draft

Status date: 2026-12-24

> **Status: internal planning document, not a public claims page.** This file contains conceptual examples of the planned SIMI language and its services. The examples, APIs, command names, compliance features, scale numbers, cost figures, and performance numbers are **not shipped claims** unless they match a **Proven** row in [AeroSLS-Marketing-Claims-Ledger.md](AeroSLS-Marketing-Claims-Ledger.md). Do not publish these sections as product capabilities.
>
> **What is proven today:** a bootable x86-64 operating system image; single-level storage; built-in relational database with SQL, transactions, indexes, constraints, and journals; built-in vector store with HNSW; partitions and quotas; capability/RBAC isolation; POSIX environments; REST API and web console; cold partition migration in tested scope; and the measured QEMU-SLS code-size and warm-start results.
>
> **Marked as planned in this pass:** ARM64/Raspberry Pi support, cross-region Raft replication, CRDT sync, compile-time compliance, automatic observability, full secret management, LLM gateway and local model serving, auto-scaling, sub-50ms latency, 99.999% availability, cost and time savings, and all "replaces Kubernetes/Consul/Vault/Kafka/Datadog/Auth0/Temporal" claims.

## 1. Edge-to-Cloud Continuum Platform

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Retail Chain with 10,000+ Stores

**Problem**: A large retailer needs consistent application behavior across cloud servers, in-store servers, and IoT devices, with seamless failover between them.

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// RetailEdgePlatform - One service, runs everywhere
service InventoryManagement {
    version: "1.0.0"
    
    config {
        // Automatically detects deployment context
        deployment_context: DeploymentContext = auto_detect()
        
        // Adjusts behavior based on where it's running
        sync_interval: duration = match deployment_context {
            Cloud => 5s,
            Store => 30s,
            IoT => 5m
        }
    }
    
    state {
        // CRDT-based inventory that syncs across locations
        inventory: CRDT.LWWRegister<ItemId, InventoryCount> {
            sync_strategy: adaptive {
                cloud_to_cloud: sync,
                store_to_cloud: async_batch,
                iot_to_store: eventual
            }
        }
        
        // Local cache for offline operation
        local_cache: KeyValue<ItemId, Item> {
            ttl: 24h
            persist_to_disk: true
        }
    }
    
    endpoint check_stock(item_id: ItemId) -> StockResult {
        pipeline {
            // Try local first
            state local_cache.get(item_id)
            
            // If not found or stale, go to nearest source
            match {
                Some(item) if fresh(item) => item,
                _ => {
                    // Automatically routes to nearest available source
                    circuit "inventory-sync" {
                        fallback: local_fallback
                    } {
                        // Try store server
                        service store_inventory.lookup(item_id)
                    }
                }
            }
            
            // Real-time stock check for critical items
            if item.is_critical {
                // Force sync with cloud for accuracy
                service cloud_inventory.verify(item_id)
            }
            
            // Update local cache
            state local_cache.put(item_id, result)
        }
    }
    
    // Automatic offline/online transition
    on NetworkStatusChange(status) {
        match status {
            Online => {
                sync_pending_updates()
                switch_to_realtime_mode()
            }
            Offline => {
                switch_to_local_mode()
                queue_operations()
            }
        }
    }
}
```

### **Why AeroSLS Wins (Concept Only)**:

**Proven today:** persistent storage, a built-in relational database and vector store, partitions, quotas, RBAC, and POSIX environments.

**Planned (not proven):** the same application code running on ARM IoT devices, x86 servers, and cloud; CRDT state; adaptive sync; and the 70% infrastructure-code reduction. ARM64 support is not built.

## 2. Multi-Region Financial Services

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Global Payment Processing

**Problem**: A fintech company needs to process payments across 5 regions with strict consistency requirements and regulatory compliance.

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// PaymentProcessor - Multi-region with strong consistency
service PaymentProcessor {
    version: "2.0.0"
    
    config {
        region: Region = detect_region()
        compliance_mode: ComplianceMode = match region {
            EU => GDPR,
            US => SOX,
            Asia => PDPA
        }
    }
    
    state {
        // Raft-consensus for payment ledger
        payment_ledger: KeyValue<TransactionId, Payment> {
            consistency: strong
            consensus: raft {
                nodes: 5
                regions: ["us-east", "eu-west", "ap-southeast", "sa-east", "me-central"]
                quorum_size: 3
            }
            replication: multi_region {
                strategy: synchronous
                conflict_resolution: last_writer_wins
            }
        }
        
        // Eventually consistent balance cache
        balances: KeyValue<AccountId, Balance> {
            consistency: read_your_writes
            cache_strategy: write_through
        }
        
        // CRDT for fraud detection counters
        fraud_scores: PNCounter {
            merge_strategy: max
        }
    }
    
    endpoint process_payment(
        payment: PaymentRequest
    ) -> Result<PaymentConfirmation, PaymentError> {
        // Start distributed trace across regions
        trace "process_payment" {
            attributes: {
                amount: payment.amount,
                currency: payment.currency,
                source_region: config.region,
                compliance: config.compliance_mode
            }
        }
        
        pipeline ProcessPayment {
            // Stage 1: Validate with circuit breaker
            stage validate {
                // Rate limit per account
                rate_limit {
                    key: payment.account_id
                    rate: 100/min
                    burst: 10
                }
                
                // Circuit breaker for fraud service
                circuit "fraud-detection" {
                    timeout: 100ms
                    fallback: skip_fraud_check
                } {
                    service fraud_detection.check(payment)
                }
                
                // Validate compliance
                validate_compliance(payment, config.compliance_mode)
            }
            
            // Stage 2: Acquire distributed lock
            stage acquire_lock {
                // Raft-based distributed lock
                let lock = consensus.acquire_lock(
                    key: payment.account_id,
                    timeout: 5s,
                    regions: "all"
                )?;
                
                // Process with lock held
                let result = with_lock(lock) {
                    // Check balance
                    let balance = state balances.get(payment.account_id)?;
                    
                    if balance.available < payment.amount {
                        return Err(PaymentError::InsufficientFunds);
                    }
                    
                    // Reserve funds
                    balance.available -= payment.amount;
                    state balances.put(payment.account_id, balance);
                    
                    // Record transaction
                    state payment_ledger.put(
                        payment.transaction_id,
                        Payment {
                            status: PaymentStatus::Processing,
                            timestamp: now(),
                            region: config.region
                        }
                    );
                };
                
                result
            }
            
            // Stage 3: Execute payment across regions
            stage execute {
                // Fan out to payment processors
                parallel {
                    timeout: 30s
                    fail_fast: false
                } {
                    // Primary processor
                    branch primary {
                        service payment_gateway.process(payment)
                    }
                    
                    // Backup processor (different region)
                    branch backup {
                        region: next_nearest_region()
                        service payment_gateway.process(payment)
                    }
                    
                    // Notification service
                    branch notify {
                        service notification.send_receipt(payment)
                    }
                }
                
                // Wait for quorum confirmation
                await_quorum(2) // At least 2 out of 3 must succeed
            }
            
            // Stage 4: Commit or rollback
            stage finalize {
                if result.success {
                    state payment_ledger.update(
                        payment.transaction_id,
                        Payment { status: PaymentStatus::Completed }
                    );
                    
                    // Emit event for analytics
                    publish "payment.completed" {
                        transaction_id: payment.transaction_id,
                        amount: payment.amount,
                        region: config.region,
                        latency: pipeline_duration()
                    }
                    
                    Ok(PaymentConfirmation {
                        transaction_id: payment.transaction_id,
                        status: "completed",
                        processed_in: config.region,
                        timestamp: now()
                    })
                } else {
                    // Saga compensation
                    compensate_payment(payment)
                    
                    Err(PaymentError::ProcessingFailed)
                }
            }
        }
    }
    
    // Multi-region health check
    endpoint health() -> HealthStatus {
        pipeline {
            parallel {
                branch raft_health {
                    consensus.health_check()
                }
                branch region_latency {
                    measure_cross_region_latency()
                }
                branch compliance {
                    verify_compliance(config.compliance_mode)
                }
            }
            
            HealthStatus {
                status: if all_healthy { "healthy" } else { "degraded" },
                regions: regional_status,
                raft_leader: current_leader,
                last_consensus: last_consensus_time
            }
        }
    }
}
```

### **Why AeroSLS Wins (Concept Only)**:

**Proven today:** SQL transactions, constraints, and journals; RBAC and capability checks; TLS and token authentication; and cold migration and two-node failover in tested scope.

**Planned (not proven):** built-in Raft consensus, cross-region replication, compile-time compliance, 99.999% availability, and automatic distributed tracing. Do not claim compliance certification or multi-region consensus.

## 3. IoT Fleet Management

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: 100,000 Connected Vehicles

**Problem**: A fleet management company needs to process telemetry from vehicles across different connectivity conditions with edge processing.

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// FleetManager - Edge-first with cloud sync
service FleetManager {
    version: "1.0.0"
    
    config {
        vehicle_id: VehicleId
        connectivity: ConnectivityMode = detect_connectivity()
        
        // Adaptive processing based on connectivity
        processing_mode: ProcessingMode = match connectivity {
            Cloud => full_analytics,
            Edge => local_processing,
            Offline => essential_only
        }
    }
    
    state {
        // Vehicle telemetry - local first
        telemetry: Stream<SensorReading> {
            buffer_size: match connectivity {
                Cloud => 1000,
                Edge => 10000,
                Offline => 100000
            }
            compression: adaptive
            priority_queue: true
        }
        
        // Digital twin - syncs when connected
        digital_twin: KeyValue<VehicleId, VehicleState> {
            sync_strategy: differential_sync
            conflict_resolution: merge_vehicle_state
        }
        
        // Route optimization - CRDT for collaborative learning
        route_quality: CRDT.ORSet<RouteId, RouteMetrics> {
            merge_strategy: weighted_average
        }
        
        // Local alert rules
        alert_rules: KeyValue<AlertId, AlertRule> {
            update_channel: "fleet-commands"
        }
    }
    
    // Process sensor data at the edge
    on SensorData(data: SensorReading) {
        pipeline ProcessTelemetry {
            // Stage 1: Filter noise
            filter data.quality > 0.8
            filter is_valid_reading(data)
            
            // Stage 2: Local anomaly detection
            map detect_anomalies(data)
            
            // Stage 3: Immediate alerts for critical issues
            if is_critical_anomaly(data) {
                // Send alert immediately regardless of connectivity
                circuit "alert-system" {
                    timeout: 1s
                    fallback: local_alert
                } {
                    service cloud_alerts.send_critical(data)
                }
                
                // Trigger local action
                trigger_local_action(data)
            }
            
            // Stage 4: Batch and compress for upload
            window tumbling(60s) {
                compress using delta_encoding
                
                // Upload when connectivity available
                if connectivity != Offline {
                    service cloud_ingestion.upload_batch(batch)
                } else {
                    // Store locally for later upload
                    state telemetry.buffer(batch)
                }
            }
            
            // Stage 5: Update digital twin
            map update_vehicle_state(data)
            state digital_twin.put(vehicle_id, current_state)
            
            // Stage 6: Learn from other vehicles (when connected)
            if connectivity == Cloud {
                // Contribute to fleet learning
                state route_quality.add(route_id, calculate_metrics(data))
                
                // Download updates from fleet
                let fleet_updates = service fleet_updates.get_updates()
                apply_fleet_learning(fleet_updates)
            }
        }
    }
    
    // OTA update with rollback
    on FirmwareUpdate(update: UpdatePackage) {
        pipeline ProcessUpdate {
            // Verify update integrity
            verify_signature(update, trusted_keys)
            verify_checksum(update)
            
            // Check vehicle state
            if !is_safe_to_update() {
                return Err(UpdateError::UnsafeVehicleState)
            }
            
            // Create backup for rollback
            backup_current_version()
            
            // Apply update with circuit breaker
            circuit "update-process" {
                failure_threshold: 1
                fallback: rollback_update
            } {
                apply_update(update)
                
                // Verify update
                run_self_test()
                
                // Report success
                service fleet_updates.report_success(vehicle_id, update.version)
            }
        }
    }
}
```

### **Why AeroSLS Wins (Concept Only)**:

**Proven today:** persistent storage, partitions, POSIX environment primitives, and REST API endpoints in tested scope.

**Planned (not proven):** the same code on an ECU, edge gateway, and cloud; automatic offline/online transition; CRDT collaborative learning; the 90% cloud-cost reduction; and OTA updates with automatic rollback. ARM64 support is not built.

## 4. Healthcare Platform

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Hospital Network with Patient Data Compliance

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// HealthPlatform - planned compliance example (not certified)
service PatientMonitoring {
    version: "1.0.0"
    
    config {
        hospital_id: HospitalId
        compliance_mode: ComplianceMode = detect_compliance()
        encryption_at_rest: bool = true
        audit_logging: bool = true
    }
    
    state {
        // PHI data with automatic encryption
        patient_data: KeyValue<PatientId, PatientRecord> {
            encryption: aes_256_gcm
            key_rotation: 24h
            access_log: enabled
            retention: match compliance_mode {
                HIPAA => 7_years,
                GDPR => 10_years,
                Default => 5_years
            }
        }
        
        // Real-time vitals with TTL
        vitals: Stream<VitalSigns> {
            ttl: 24h
            aggregation: 1m_windows
        }
        
        // Audit trail - immutable
        audit_log: KeyValue<AuditId, AuditEntry> {
            immutability: blockchain_backed
            retention: permanent
        }
    }
    
    endpoint monitor_patient(
        patient_id: PatientId,
        vitals: VitalSigns
    ) -> HealthAlert {
        // planned audit example (not a compliance claim)
        audit "patient_monitoring" {
            patient_id: patient_id,
            action: "vitals_check",
            timestamp: now(),
            user: current_user,
            purpose: "monitoring"
        }
        
        pipeline MonitorPatient {
            // Validate authorization
            stage authorize {
                verify_hipaa_authorization(current_user, patient_id)
                verify_consent(patient_id, "monitoring")
            }
            
            // Process vitals
            stage process_vitals {
                // Anomaly detection
                let baseline = state patient_data.get(patient_id)?.baseline;
                let anomalies = detect_anomalies(vitals, baseline);
                
                // Risk scoring
                let risk_score = calculate_risk_score(anomalies);
                
                // Critical alert with escalation
                if risk_score > 0.8 {
                    // Immediate notification to medical staff
                    circuit "alert-system" {
                        timeout: 5s
                        retry: 3
                        escalation: escalate_to_supervisor
                    } {
                        service alert_system.send_critical(
                            patient_id,
                            risk_score,
                            anomalies
                        )
                    }
                    
                    // Trigger emergency protocols
                    trigger_emergency_protocol(patient_id)
                }
                
                // Update patient record
                state patient_data.update(patient_id, {
                    last_vitals: vitals,
                    risk_score: risk_score,
                    updated_at: now()
                })
                
                // Log to audit trail
                state audit_log.append(AuditEntry {
                    patient_id: patient_id,
                    action: "vitals_processed",
                    risk_score: risk_score,
                    timestamp: now()
                })
                
                HealthAlert {
                    patient_id: patient_id,
                    risk_level: risk_score,
                    anomalies: anomalies,
                    recommended_action: determine_action(risk_score)
                }
            }
        }
    }
    
    // Cross-hospital data sharing
    endpoint share_patient_data(
        patient_id: PatientId,
        target_hospital: HospitalId,
        purpose: String
    ) -> DataSharingResult {
        // Verify consent and compliance
        verify_data_sharing_consent(patient_id, target_hospital)
        verify_cross_border_compliance(source_hospital, target_hospital)
        
        pipeline ShareData {
            // Encrypt for transmission
            map encrypt_for_transport
            
            // Share with audit
            circuit "hospital-connection" {
                timeout: 30s
                encryption: tls_1_3
            } {
                service target_hospital.receive_patient_data(
                    patient_id,
                    encrypted_data,
                    consent_proof
                )
            }
            
            // Log data sharing
            state audit_log.append(AuditEntry {
                action: "data_shared",
                target: target_hospital,
                purpose: purpose,
                legal_basis: consent_proof
            })
        }
    }
}
```

### **Why AeroSLS Wins (Concept Only)**:

**Proven today:** database journals, RBAC and capabilities, TLS and authentication, and partition isolation in tested scope.

**Planned (not proven):** automatic AES key rotation, blockchain-backed immutable audit, cross-border compliance handled by the platform, compile-time PHI leak prevention, and the 50% code reduction. AeroSLS makes no HIPAA or GDPR certification claim.

## 5. Real-Time Gaming Platform

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Multiplayer Game with 1M+ Concurrent Users

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// GameServer - Low latency with automatic scaling
service GameServer {
    version: "1.0.0"
    
    config {
        game_mode: GameMode
        max_players: int = 100
        tick_rate: int = 60  // 60Hz game loop
        
        // Auto-scaling configuration
        scaling: ScalingConfig = {
            min_instances: 10,
            max_instances: 1000,
            scale_up_threshold: 0.7,
            scale_down_threshold: 0.3
        }
    }
    
    state {
        // Game state - CRDT for conflict-free updates
        game_state: CRDT.LWWRegister<GameId, GameState> {
            merge_strategy: authoritative_server
            sync_interval: 50ms  // 20Hz state sync
        }
        
        // Player sessions - local with fast access
        player_sessions: KeyValue<PlayerId, PlayerSession> {
            backend: memory_mapped
            ttl: match player.status {
                Active => 30m,
                Idle => 5m,
                Disconnected => 1m
            }
        }
        
        // Leaderboard - eventually consistent
        leaderboard: CRDT.PNCounter {
            sync_interval: 1s
            top_n: 100
        }
        
        // Matchmaking queue
        matchmaking: KeyValue<RegionId, Queue<PlayerId>> {
            consistency: causal
        }
    }
    
    // Game tick - runs at 60Hz
    on GameTick(tick: TickNumber) {
        pipeline ProcessGameTick {
            // Stage 1: Process player inputs
            stage process_inputs {
                parallel {
                    max_concurrency: 100
                    timeout: 15ms  // Must complete within tick
                } {
                    map process_player_input
                    map validate_moves
                    map detect_collisions
                }
            }
            
            // Stage 2: Update game state
            stage update_state {
                // Use CRDT for conflict-free updates
                map update_positions
                map resolve_interactions
                map apply_game_rules
                
                // Update game state
                state game_state.merge(current_tick, new_state)
            }
            
            // Stage 3: Broadcast to players
            stage broadcast {
                // Only send what each player needs
                map calculate_player_view
                
                parallel {
                    max_concurrency: 100
                } {
                    // Send state to each player
                    for player in active_players {
                        circuit "player-connection" {
                            timeout: 10ms
                            fallback: queue_for_reconnect
                        } {
                            service player.send_game_state(
                                player_id,
                                player_view,
                                tick
                            )
                        }
                    }
                }
            }
            
            // Stage 4: Update metrics
            stage metrics {
                metric "game_tick_duration" {
                    value: tick_duration
                    unit: milliseconds
                }
                
                metric "active_players" {
                    value: active_players.count
                }
                
                // Auto-scale based on load
                if active_players.count > config.max_players * 0.8 {
                    trigger_scale_up()
                }
            }
        }
    }
    
    // Matchmaking with latency-based grouping
    endpoint find_match(
        player: PlayerProfile
    ) -> MatchResult {
        pipeline FindMatch {
            // Determine best region
            let best_region = find_lowest_latency_region(player)
            
            // Get queue for region
            let queue = state matchmaking.get(best_region)
            
            // Find best match
            let match = find_best_match(player, queue)
            
            if match.is_some() {
                // Create game session
                let game_id = create_game_session(match)
                
                // Notify players
                for player in match.players {
                    service player.notify_match_found(
                        player.id,
                        game_id,
                        match.server_address
                    )
                }
                
                Ok(MatchResult {
                    game_id: game_id,
                    server: best_game_server(),
                    players: match.players
                })
            } else {
                // Add to queue
                state matchmaking.enqueue(best_region, player.id)
                
                // Estimated wait time
                Ok(MatchResult {
                    status: "queued",
                    estimated_wait: calculate_wait_time(queue),
                    position: queue.position(player.id)
                })
            }
        }
    }
}
```

### **Why AeroSLS Wins (Concept Only)**:

**Proven today:** local database and vector store, REST API, and web console in tested scope.

**Planned (not proven):** CRDT lock-free state, automatic scaling, sub-50ms latency, the 10-to-10,000 player range, and the 40% server-cost reduction. No 1M-concurrent-user benchmark exists.

## 6. AI/ML Inference Platform

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Distributed ML Inference Across Edge and Cloud

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// MLPlatform - Intelligent model routing
service MLInferencePlatform {
    version: "1.0.0"
    
    config {
        available_models: [ModelConfig]
        
        // Hardware-aware configuration
        hardware: HardwareProfile = detect_hardware()
        
        // Model routing strategy
        routing: RoutingStrategy = {
            prefer_local: true,
            max_latency: 200ms,
            fallback_to_cloud: true
        }
    }
    
    state {
        // Model registry
        models: KeyValue<ModelId, ModelMetadata> {
            versioning: enabled
            rollback: automatic
        }
        
        // Inference cache
        inference_cache: Cache<InputHash, InferenceResult> {
            max_size: 10GB
            eviction: lru
            similarity_matching: enabled
        }
        
        // Model metrics for A/B testing
        model_metrics: KeyValue<ModelId, ModelMetrics> {
            aggregation: sliding_window(1h)
        }
    }
    
    endpoint infer(
        request: InferenceRequest
    ) -> Result<InferenceResult, InferenceError> {
        trace "ml_inference" {
            attributes: {
                model: request.model_id,
                hardware: config.hardware,
                batch_size: request.batch_size
            }
        }
        
        pipeline RunInference {
            // Stage 1: Check cache
            stage check_cache {
                let cache_key = hash(request.input)
                let cached = state inference_cache.get(cache_key)
                
                if cached.is_some() && !is_expired(cached) {
                    metric "cache_hit" { increment }
                    return Ok(cached.unwrap())
                }
                
                metric "cache_miss" { increment }
            }
            
            // Stage 2: Select optimal model/hardware
            stage select_model {
                // Choose best model version
                let model = select_best_model(
                    request.model_id,
                    config.hardware,
                    config.routing
                )
                
                // Choose execution target
                let target = select_execution_target(
                    model,
                    request.input_size,
                    config.routing.max_latency
                )
                
                (model, target)
            }
            
            // Stage 3: Execute inference
            stage execute {
                match target {
                    // Local GPU inference
                    Local if has_gpu() => {
                        circuit "local-gpu" {
                            timeout: 50ms
                            fallback: try_cpu
                        } {
                            run_local_gpu_inference(model, request.input)
                        }
                    }
                    
                    // Local CPU inference
                    Local => {
                        run_local_cpu_inference(model, request.input)
                    }
                    
                    // Edge inference
                    Edge(edge_id) => {
                        circuit "edge-inference" {
                            timeout: 100ms
                            fallback: try_cloud
                        } {
                            service edge_{edge_id}.infer(model.id, request.input)
                        }
                    }
                    
                    // Cloud inference
                    Cloud(region) => {
                        service cloud_inference.infer(
                            model.id,
                            request.input,
                            region
                        )
                    }
                    
                    // Specialized hardware
                    TPU => {
                        service tpu_cluster.infer(model.id, request.input)
                    }
                }
            }
            
            // Stage 4: Post-process results
            stage post_process {
                // Apply business logic
                map apply_thresholds
                map apply_filters
                map format_response
                
                // Cache result
                state inference_cache.put(
                    cache_key,
                    result,
                    ttl: calculate_cache_ttl(request)
                )
                
                // Update model metrics
                state model_metrics.update(model.id, {
                    latency: pipeline_duration(),
                    batch_size: request.batch_size,
                    hardware: config.hardware
                })
                
                Ok(result)
            }
        }
    }
    
    // Model A/B testing
    endpoint ab_test(
        request: InferenceRequest
    ) -> InferenceResult {
        // Route to A or B model based on experiment
        let model = ab_test_router.select_model(
            request.model_id,
            config.ab_test_config
        )
        
        // Run inference with selected model
        let result = self.infer({
            ...request,
            model_id: model
        })
        
        // Record experiment metrics
        record_ab_test_metrics(
            experiment_id,
            model,
            result
        )
        
        result
    }
}
```

### **Why AeroSLS Wins (Concept Only)**:

**Proven today:** a built-in relational database, built-in vector store, and REST API.

**Planned (not proven):** automatic hardware detection, GPU/CPU/TPU failover, the 60% inference-cost reduction, built-in A/B testing, and the same model serving edge and cloud. No built-in LLM gateway or model server was found in the checked tree.

## 7. Start Small, Scale Big (Planned)

The `simi` commands in the original draft are not shipped. They are planned tooling. The current proven deployment path is to build the ISO, boot it under QEMU, and use partitions and POSIX environments. See `README.md` and `deploy/deploy.sh`.

**Planned (not proven):** one-command staging, edge, and multi-region deployment; automatic hardware, network, and scale adaptation; and "same code everywhere."

## Business Impact Summary (Removed — Unverified)

The original cost, performance, and time-to-market figures in this section had no measured evidence. They were removed. Do not publish percentage savings, uptime, latency, scaling, or time-to-market claims without evidence in [AeroSLS-Marketing-Claims-Ledger.md](AeroSLS-Marketing-Claims-Ledger.md).

---

## 1. Personal AI Assistant with Local LLM (Planned Concept)

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Privacy-First Personal Assistant

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// Personal AI Assistant - planned local example
service PersonalAssistant {
    version: "1.0.0"
    
    config {
        // Auto-detects available hardware
        hardware: HardwareProfile = auto_detect()
        
        // Model selection based on hardware
        model: ModelConfig = match hardware.gpu_memory {
            >= 8GB => "llama-3-8b-q4",
            >= 4GB => "phi-3-mini-4k",
            _ => "tinyllama-1.1b"
        }
        
        // Privacy settings
        privacy: PrivacyConfig = {
            local_only: true,
            data_retention: 30d,
            anonymize_logs: true
        }
    }
    
    state {
        // Personal knowledge base - encrypted local storage
        knowledge_base: KeyValue<String, KnowledgeEntry> {
            backend: rocksdb
            path: "~/.assistant/knowledge.db"
            encryption: aes_256_gcm
        }
        
        // Conversation history with automatic summarization
        conversations: KeyValue<ConversationId, Conversation> {
            max_size: 1GB
            compression: zstd
            auto_summarize: when_size > 100MB
        }
        
        // Semantic search index
        search_index: Vector<Embedding> {
            dimension: 384
            index_type: hnsw
            max_elements: 100000
        }
        
        // Task queue
        task_queue: Queue<Task> {
            persistence: planned_sql_adapter
            retry_policy: exponential_backoff
        }
    }
    
    endpoint chat(
        message: String,
        context: ConversationContext
    ) -> AssistantResponse {
        trace "assistant_chat" {
            attributes: {
                model: config.model.name,
                context_length: context.history.length
            }
        }
        
        pipeline ProcessMessage {
            // Stage 1: Understand intent
            stage understand {
                // Classify message intent
                let intent = classify_intent(message)
                
                // Extract entities
                let entities = extract_entities(message)
                
                // Determine if local knowledge needed
                let needs_knowledge = requires_knowledge(intent)
                
                (intent, entities, needs_knowledge)
            }
            
            // Stage 2: Retrieve relevant knowledge
            stage retrieve_knowledge {
                if needs_knowledge {
                    // Semantic search in local knowledge base
                    let query_embedding = embed(message)
                    let relevant = state search_index.search(
                        query_embedding,
                        top_k: 5,
                        threshold: 0.7
                    )
                    
                    // Retrieve full documents
                    let documents = relevant.map(|r| {
                        state knowledge_base.get(r.id)
                    })
                    
                    documents
                } else {
                    []
                }
            }
            
            // Stage 3: Build prompt
            stage build_prompt {
                // Format conversation history
                let history = format_conversation_history(
                    context.history,
                    max_tokens: 2000
                )
                
                // Include relevant knowledge
                let knowledge_context = format_knowledge(documents)
                
                // Add system prompt
                let system_prompt = build_system_prompt(
                    user_preferences,
                    current_time,
                    user_location
                )
                
                // Build complete prompt
                Prompt {
                    system: system_prompt,
                    knowledge: knowledge_context,
                    history: history,
                    query: message
                }
            }
            
            // Stage 4: Run inference locally
            stage infer {
                // Select optimal backend
                let backend = match hardware {
                    GPU => "cuda",
                    Apple => "metal",
                    CPU => match has_avx2() {
                        true => "llama.cpp",
                        false => "onnx"
                    }
                }
                
                // Run model with circuit breaker
                circuit "local-inference" {
                    timeout: 30s
                    fallback: use_smaller_model
                } {
                    run_local_inference(
                        model: config.model,
                        prompt: prompt,
                        backend: backend,
                        max_tokens: 500
                    )
                }
            }
            
            // Stage 5: Post-process response
            stage post_process {
                // Extract actions
                let actions = extract_actions(response)
                
                // Execute actions
                for action in actions {
                    match action {
                        Action::CreateReminder(reminder) => {
                            state task_queue.push(reminder)
                        }
                        Action::SaveNote(note) => {
                            // Embed and store
                            let embedding = embed(note.content)
                            state knowledge_base.put(note.id, note)
                            state search_index.insert(embedding, note.id)
                        }
                        Action::SearchWeb(query) => {
                            // Optional: search with privacy
                            if config.privacy.allow_web_search {
                                search_web_anonymously(query)
                            }
                        }
                        Action::ExecuteCommand(cmd) => {
                            // Sandboxed execution
                            execute_in_sandbox(cmd)
                        }
                    }
                }
                
                // Save conversation
                state conversations.update(context.conversation_id, {
                    messages: append(message, response),
                    summary: update_summary(),
                    timestamp: now()
                })
                
                // Return formatted response
                AssistantResponse {
                    text: response.text,
                    actions: actions,
                    confidence: response.confidence,
                    sources: documents,
                    processing_time: pipeline_duration()
                }
            }
        }
    }
    
    // Daily digest generation
    schedule "0 7 * * *" {  // 7 AM daily
        pipeline GenerateDigest {
            // Summarize yesterday's conversations
            let conversations = state conversations.range(
                start: yesterday(),
                end: now()
            )
            
            // Generate digest
            let digest = summarize_conversations(conversations)
            
            // Generate task list
            let tasks = state task_queue.get_pending()
            
            // Send notification
            notify(DigestNotification {
                summary: digest,
                tasks: tasks,
                weather: get_local_weather(),
                calendar: get_today_calendar()
            })
        }
    }
}
```

### **Why AeroSLS Wins Locally (Concept Only)**:

**Proven today:** the built-in relational database and vector store can support local data and semantic search. POSIX environments, partitions, and persistent storage exist.

**Planned (not proven):** automatic GPU/CPU adaptation, local model serving, automatic scheduling, zero-configuration tuning, and "all data stays on your machine" as a product guarantee. Do not claim a built-in LLM gateway or local LLM runtime.

## 2. Personal Finance Manager (Planned Concept)

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Local-First Finance Tracking

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// Personal Finance Manager - Privacy-first, local-first
service FinanceManager {
    version: "1.0.0"
    
    config {
        currency: Currency = detect_locale_currency()
        data_dir: path = "~/.finance"
        backup: BackupConfig = {
            local: true,
            frequency: daily,
            keep: 30
        }
    }
    
    state {
        // Encrypted transaction ledger
        transactions: KeyValue<TransactionId, Transaction> {
            encryption: aes_256_gcm
            indexes: [date, category, amount, merchant]
        }
        
        // Budget categories
        budgets: KeyValue<CategoryId, Budget> {
            versioning: enabled
        }
        
        // Recurring bills
        recurring: KeyValue<BillId, RecurringBill> {
            schedule_engine: builtin
        }
        
        // Receipts - OCR processed locally
        receipts: KeyValue<ReceiptId, Receipt> {
            ocr_engine: local_tesseract
        }
    }
    
    endpoint import_transaction(
        source: TransactionSource
    ) -> ImportResult {
        pipeline ImportTransaction {
            // Stage 1: Parse based on source
            stage parse {
                match source {
                    // CSV from bank
                    File(path) if path.ends_with(".csv") => {
                        parse_csv_transactions(path)
                    }
                    
                    // PDF statement
                    File(path) if path.ends_with(".pdf") => {
                        parse_pdf_statement(path)
                    }
                    
                    // Photo of receipt
                    Image(data) => {
                        // Local OCR
                        let text = local_ocr(data)
                        parse_receipt_text(text)
                    }
                    
                    // Manual entry
                    Manual(entry) => {
                        [entry]
                    }
                }
            }
            
            // Stage 2: Categorize
            stage categorize {
                map |transaction| {
                    // Local ML-based categorization
                    let category = classify_transaction(
                        transaction.description,
                        transaction.amount,
                        transaction.merchant
                    )
                    
                    // Learn from corrections
                    update_categorization_model(transaction, category)
                    
                    Transaction {
                        ...transaction,
                        category: category,
                        categorized_at: now()
                    }
                }
            }
            
            // Stage 3: Store
            stage store {
                for transaction in transactions {
                    // Check for duplicates
                    if !is_duplicate(transaction) {
                        state transactions.put(
                            transaction.id,
                            transaction
                        )
                        
                        // Update budget
                        let budget = state budgets.get(transaction.category)
                        budget.spent += transaction.amount
                        state budgets.put(transaction.category, budget)
                        
                        // Check budget alerts
                        if budget.spent > budget.limit * 0.9 {
                            notify(BudgetAlert {
                                category: transaction.category,
                                spent: budget.spent,
                                limit: budget.limit,
                                remaining: budget.limit - budget.spent
                            })
                        }
                    }
                }
                
                ImportResult {
                    imported: new_transactions.count,
                    duplicates: duplicates.count,
                    errors: errors.count
                }
            }
        }
    }
    
    // Generate financial reports locally
    endpoint generate_report(
        config: ReportConfig
    ) -> FinancialReport {
        pipeline GenerateReport {
            // Fetch transactions for period
            let transactions = state transactions.range(
                start: config.start_date,
                end: config.end_date
            )
            
            // Calculate summaries
            let summary = FinancialSummary {
                income: transactions
                    .filter(t => t.amount > 0)
                    .sum(t => t.amount),
                expenses: transactions
                    .filter(t => t.amount < 0)
                    .sum(t => t.amount.abs()),
                by_category: transactions
                    .group_by(t => t.category)
                    .map((cat, txns) => CategorySummary {
                        category: cat,
                        total: txns.sum(t => t.amount),
                        count: txns.count(),
                        budget: state budgets.get(cat)?.limit,
                        percent_of_budget: txns.sum(t => t.amount) / state budgets.get(cat)?.limit
                    }),
                by_merchant: transactions
                    .group_by(t => t.merchant)
                    .map((merchant, txns) => MerchantSummary {
                        merchant: merchant,
                        total: txns.sum(t => t.amount),
                        visits: txns.count(),
                        average: txns.sum(t => t.amount) / txns.count()
                    })
            }
            
            // Generate insights
            let insights = generate_insights(summary)
            
            // Generate charts
            let charts = generate_charts(summary)
            
            FinancialReport {
                summary: summary,
                insights: insights,
                charts: charts,
                generated_at: now(),
                period: config
            }
        }
    }
}
```

## 3. Local Development Environment Manager (Planned Concept)

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Personal Dev Environment Orchestrator

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// DevEnv Manager - Your personal infrastructure
service DevEnvironment {
    version: "1.0.0"
    
    config {
        projects_dir: path = "~/projects"
        services_dir: path = "~/.devenv/services"
        
        // Service catalog
        available_services: [ServiceTemplate] = [
            { name: "postgres", version: "16", port: 5432 },
            { name: "redis", version: "7", port: 6379 },
            { name: "kafka", version: "3.6", port: 9092 },
            { name: "elasticsearch", version: "8", port: 9200 }
        ]
    }
    
    state {
        // Running services
        services: KeyValue<ServiceId, ServiceInstance> {
            persistence: planned_sql_adapter
        }
        
        // Project configurations
        projects: KeyValue<ProjectId, ProjectConfig> {
            watch: enabled
            auto_restart: on_config_change
        }
        
        // Environment variables
        env_vars: KeyValue<ProjectId, Environment> {
            encryption: enabled
        }
    }
    
    // Start a complete development environment
    endpoint start_project(
        project_id: ProjectId
    ) -> DevEnvironment {
        pipeline StartProject {
            // Stage 1: Load project config
            stage load_config {
                let config = state projects.get(project_id)?;
                
                // Parse project dependencies
                let dependencies = parse_dependencies(config)
                
                (config, dependencies)
            }
            
            // Stage 2: Start required services
            stage start_services {
                parallel {
                    max_concurrency: 10
                } {
                    for service in dependencies {
                        // Check if already running
                        let running = state services.get(service.name)
                        
                        if running.is_none() || !running.is_healthy() {
                            // Start service
                            let instance = start_service({
                                name: service.name,
                                version: service.version,
                                port: find_available_port(service.default_port),
                                config: service.config
                            })
                            
                            // Wait for health check
                            wait_for_health(instance, timeout: 30s)
                            
                            // Register
                            state services.put(service.name, instance)
                        }
                    }
                }
            }
            
            // Stage 3: Set up project
            stage setup_project {
                // Load environment variables
                let env = state env_vars.get(project_id)?;
                
                // Generate .env file
                generate_env_file(config.path, {
                    ...env,
                    ...get_service_connection_strings()
                })
                
                // Run setup commands
                for command in config.setup_commands {
                    run_command(command, cwd: config.path)
                }
                
                // Start development server
                let server = start_dev_server({
                    command: config.dev_command,
                    cwd: config.path,
                    env: load_env(project_id)
                })
                
                DevEnvironment {
                    project: config.name,
                    services: running_services,
                    urls: {
                        app: "http://localhost:${config.port}",
                        ...service_urls
                    },
                    status: "running"
                }
            }
        }
    }
    
    // Save and restore environment snapshots
    endpoint save_snapshot(
        project_id: ProjectId
    ) -> SnapshotId {
        pipeline SaveSnapshot {
            // Capture service states
            let service_states = state services.all()
                .map(s => capture_service_state(s))
            
            // Capture database state
            let db_state = capture_database_state(project_id)
            
            // Create snapshot
            Snapshot {
                project_id: project_id,
                timestamp: now(),
                services: service_states,
                databases: db_state,
                env_vars: state env_vars.get(project_id)
            }
        }
    }
}
```

## 4. Personal Media Server (Planned Concept)

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Local Media Library with AI Enhancement

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// MediaServer - Local media management with AI
service MediaServer {
    version: "1.0.0"
    
    config {
        media_dir: path = "~/media"
        transcode: TranscodeConfig = {
            hardware: auto_detect,  // Uses GPU if available
            preferred_format: "h265",
            quality: 23  // CRF value
        }
    }
    
    state {
        // Media library index
        library: KeyValue<MediaId, MediaItem> {
            indexes: [title, year, genre, actors, director]
        }
        
        // AI-generated metadata
        metadata: KeyValue<MediaId, AIMetadata> {
            engine: planned_local_model
        }
        
        // Thumbnails and previews
        thumbnails: KeyValue<MediaId, ThumbnailSet> {
            storage: filesystem
            path: "~/.media/thumbnails"
        }
        
        // Watch history
        history: KeyValue<UserId, WatchHistory> {
            privacy: local_only
        }
    }
    
    endpoint import_media(
        path: Path
    ) -> ImportResult {
        pipeline ImportMedia {
            // Stage 1: Discover media files
            stage discover {
                let files = scan_directory(path, {
                    extensions: [".mkv", ".mp4", ".avi", ".m4v"],
                    recursive: true
                })
                
                // Filter already imported
                let new_files = files.filter(f => {
                    state library.get(hash_file(f)).is_none()
                })
                
                new_files
            }
            
            // Stage 2: Generate thumbnails
            stage generate_thumbnails {
                parallel {
                    max_concurrency: config.hardware.cpu_cores
                } {
                    for file in new_files {
                        let thumbnails = generate_thumbnails(file, {
                            count: 10,
                            interval: "10%",
                            quality: 85
                        })
                        
                        state thumbnails.put(file.id, thumbnails)
                    }
                }
            }
            
            // Stage 3: AI metadata extraction
            stage extract_metadata {
                for file in new_files {
                    // Extract basic metadata
                    let basic = extract_media_info(file)
                    
                    // AI enhancement using local model
                    let ai_metadata = enhance_with_ai({
                        title: basic.title,
                        description: basic.description,
                        cast: basic.cast
                    })
                    
                    // Generate content tags
                    let tags = generate_content_tags(basic, ai_metadata)
                    
                    // Calculate content similarity
                    let embedding = generate_content_embedding(basic)
                    
                    MediaItem {
                        id: file.id,
                        path: file.path,
                        metadata: {
                            ...basic,
                            ...ai_metadata
                        },
                        tags: tags,
                        embedding: embedding,
                        imported_at: now()
                    }
                }
            }
            
            // Stage 4: Store and index
            stage store {
                for item in items {
                    state library.put(item.id, item)
                    
                    // Build search index
                    state search_index.insert(
                        item.embedding,
                        item.id
                    )
                }
                
                ImportResult {
                    imported: items.count,
                    total_size: items.sum(i => i.size),
                    duration: pipeline_duration()
                }
            }
        }
    }
    
    // Smart recommendations
    endpoint get_recommendations(
        user_id: UserId
    ) -> [MediaItem] {
        pipeline GetRecommendations {
            // Get watch history
            let history = state history.get(user_id)?
            
            // Find similar content using embeddings
            let similar = state search_index.find_similar(
                history.last_watched?.embedding,
                top_k: 20
            )
            
            // Filter by preferences
            let filtered = filter_by_preferences(similar, user_preferences)
            
            // Sort by relevance
            sort by relevance_score descending
            
            take 10
        }
    }
}
```

## 5. Personal Knowledge Management (Planned Concept)

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Second Brain / Zettelkasten System

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// KnowledgeBase - Your personal second brain
service KnowledgeBase {
    version: "1.0.0"
    
    config {
        vault_path: path = "~/vault"
        sync: SyncConfig = {
            method: local_only,  // or git, syncthing, icloud
            auto_commit: true,
            conflict_resolution: always_ask
        }
    }
    
    state {
        // Notes and documents
        notes: KeyValue<NoteId, Note> {
            format: markdown
            versioning: git_backed
        }
        
        // Bidirectional links
        links: Graph<NoteId, Link> {
            type: directed
            weighted: true
        }
        
        // Tags and categories
        tags: KeyValue<TagId, Tag> {
            auto_complete: enabled
        }
        
        // Daily journal
        journal: KeyValue<Date, JournalEntry> {
            template: daily_reflection
        }
        
        // Task management
        tasks: KeyValue<TaskId, Task> {
            integration: [notes, journal]
        }
        
        // Full-text search
        search_index: FullTextIndex {
            engine: tantivy
            fields: [title, content, tags]
        }
    }
    
    endpoint create_note(
        note: NewNote
    ) -> Note {
        pipeline CreateNote {
            // Auto-tag based on content
            let suggested_tags = suggest_tags(note.content)
            
            // Find related notes
            let related = find_related_notes(note.content)
            
            // Create note with links
            let new_note = Note {
                title: note.title,
                content: note.content,
                tags: merge_tags(note.tags, suggested_tags),
                links: extract_links(note.content),
                backlinks: [],
                created_at: now(),
                modified_at: now()
            }
            
            // Store note
            state notes.put(new_note.id, new_note)
            
            // Update link graph
            for link in new_note.links {
                state links.add_edge(new_note.id, link.target, {
                    type: link.type,
                    context: link.context
                })
            }
            
            // Index for search
            state search_index.index(new_note)
            
            new_note
        }
    }
    
    // Daily reflection
    schedule "21:00" {  // 9 PM daily
        pipeline DailyReflection {
            // Get today's notes
            let todays_notes = state notes.range(
                created: today()
            )
            
            // Get open tasks
            let open_tasks = state tasks.filter(
                status: "open"
            )
            
            // Generate journal prompt
            let prompt = generate_reflection_prompt(
                todays_notes,
                open_tasks
            )
            
            // Create journal entry
            state journal.put(today(), JournalEntry {
                prompt: prompt,
                notes_created: todays_notes.count,
                tasks_completed: completed_today.count,
                reflection: ""  // To be filled by user
            })
            
            // Notify user
            notify(ReflectionReminder {
                message: "Time for your daily reflection!",
                prompt: prompt
            })
        }
    }
    
    // Knowledge graph visualization
    endpoint get_knowledge_graph() -> GraphData {
        pipeline BuildGraph {
            // Get all notes
            let notes = state notes.all()
            
            // Build node list
            let nodes = notes.map(n => GraphNode {
                id: n.id,
                label: n.title,
                size: n.backlinks.count,
                color: category_color(n.category),
                tags: n.tags
            })
            
            // Build edge list
            let edges = state links.all()
                .map(l => GraphEdge {
                    source: l.source,
                    target: l.target,
                    weight: l.strength,
                    type: l.type
                })
            
            // Calculate graph metrics
            let metrics = calculate_graph_metrics(nodes, edges)
            
            GraphData {
                nodes: nodes,
                edges: edges,
                metrics: metrics,
                clusters: detect_clusters(nodes, edges),
                central_nodes: find_central_nodes(metrics)
            }
        }
    }
}
```

## 6. Personal Automation Hub (Planned Concept)

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Local IFTTT/Zapier Alternative

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// AutomationHub - Personal automation engine
service AutomationHub {
    version: "1.0.0"
    
    config {
        triggers: [TriggerConfig]
        actions: [ActionConfig]
        max_concurrent: 5
    }
    
    state {
        // Automation rules
        rules: KeyValue<RuleId, AutomationRule> {
            versioning: enabled
            testing: dry_run_mode
        }
        
        // Event log
        events: Stream<AutomationEvent> {
            retention: 30d
        }
        
        // State variables
        variables: KeyValue<String, Value> {
            persistence: planned_sql_adapter
        }
    }
    
    // Define automation rule
    endpoint create_rule(
        rule: NewRule
    ) -> AutomationRule {
        pipeline CreateRule {
            // Validate trigger and action
            validate_trigger(rule.trigger)
            validate_action(rule.action)
            
            // Test in dry run mode
            let test_result = test_rule(rule)
            
            if test_result.success {
                // Activate rule
                let active_rule = AutomationRule {
                    trigger: rule.trigger,
                    action: rule.action,
                    conditions: rule.conditions,
                    status: "active",
                    created: now()
                }
                
                state rules.put(active_rule.id, active_rule)
                
                // Start trigger listener
                start_trigger_listener(active_rule)
                
                active_rule
            } else {
                return Err(test_result.error)
            }
        }
    }
    
    // Example triggers (local only)
    trigger FileChange(path: "~/Downloads/*.pdf") {
        pipeline {
            // When PDF downloaded, auto-organize
            let file = event.file
            
            // Extract text locally
            let text = local_ocr(file)
            
            // Categorize
            let category = classify_document(text)
            
            // Move to appropriate folder
            move_file(file, "~/Documents/${category}/${file.name}")
            
            // Extract due dates
            let dates = extract_dates(text)
            for date in dates {
                state tasks.add({
                    title: "Review: ${file.name}",
                    due_date: date,
                    source: file.path
                })
            }
            
            // Notify
            notify("📄 Organized: ${file.name} → ${category}")
        }
    }
    
    trigger TimeOfDay("08:00") {
        pipeline MorningRoutine {
            // Fetch weather
            let weather = get_local_weather()
            
            // Get calendar
            let calendar = get_today_calendar()
            
            // Get tasks
            let tasks = state tasks.get_due_today()
            
            // Generate briefing
            let briefing = generate_morning_briefing({
                weather: weather,
                calendar: calendar,
                tasks: tasks,
                news: get_news_headlines()
            })
            
            // Send to preferred output
            match config.preferred_output {
                "voice" => speak_briefing(briefing),
                "display" => show_notification(briefing),
                "email" => send_daily_digest(briefing)
            }
        }
    }
    
    trigger ClipboardPattern(regex: "\\b[A-Z]{2}\\d{9}\\b") {
        pipeline TrackingNumber {
            // Detected tracking number in clipboard
            let tracking = event.match
            
            // Look up status
            let status = track_package(tracking)
            
            // Save to tracking list
            state packages.put(tracking, {
                number: tracking,
                status: status,
                detected_at: now()
            })
            
            // Show notification
            notify("📦 Tracking: ${status.summary}")
        }
    }
}
```

## 7. Local Development Tools (Planned Concept)

> **Status: planned concept.** The SIMI code below is a design sketch, not shipped syntax. Claims in this section are planned unless listed in the [marketing claims ledger](AeroSLS-Marketing-Claims-Ledger.md).


### Use Case: Personal Code Assistant & Generator

```plaintext
// PLANNED CONCEPT - illustrative syntax, not shipped
// CodeGenie - Local code generation and analysis
service CodeGenie {
    version: "1.0.0"
    
    config {
        project_dir: path
        model: ModelConfig = {
            local: true,
            model: "codellama-7b-q4",  // Runs locally
            context_size: 4096
        }
    }
    
    state {
        // Codebase index
        codebase: KeyValue<FileId, CodeFile> {
            indexes: [language, framework, exports]
        }
        
        // Documentation cache
        docs: KeyValue<SymbolId, Documentation> {
            source: local_only
        }
        
        // Code generation templates
        templates: KeyValue<TemplateId, CodeTemplate> {
            customizable: true
        }
    }
    
    endpoint generate_code(
        description: String,
        context: CodeContext
    ) -> GeneratedCode {
        pipeline GenerateCode {
            // Understand intent
            let intent = parse_intent(description)
            
            // Gather context
            let project_context = gather_project_context({
                current_file: context.file,
                related_files: find_related_files(context.file),
                dependencies: parse_dependencies(),
                coding_style: learn_coding_style()
            })
            
            // Generate code locally
            let code = run_local_model({
                model: config.model,
                prompt: build_prompt(intent, project_context),
                max_tokens: 1000,
                temperature: 0.3
            })
            
            // Validate generated code
            let validation = validate_code({
                syntax: check_syntax(code),
                types: check_types(code, project_context),
                style: check_style(code, project_context.style),
                tests: generate_tests(code)
            })
            
            if validation.passes {
                GeneratedCode {
                    code: code,
                    language: context.language,
                    explanation: generate_explanation(code),
                    tests: validation.tests,
                    imports: extract_required_imports(code)
                }
            } else {
                // Fix and regenerate
                regenerate_with_fixes(code, validation.errors)
            }
        }
    }
    
    // Analyze codebase
    endpoint analyze_project() -> ProjectAnalysis {
        pipeline AnalyzeProject {
            // Index all files
            let files = scan_project_files()
            for file in files {
                state codebase.put(file.id, file)
            }
            
            // Analyze dependencies
            let deps = analyze_dependencies(files)
            
            // Find dead code
            let dead_code = find_unused_code(files)
            
            // Security scan
            let vulnerabilities = scan_vulnerabilities(files)
            
            // Performance issues
            let perf_issues = find_performance_issues(files)
            
            ProjectAnalysis {
                files: files.count,
                languages: detect_languages(files),
                dependencies: deps,
                dead_code: dead_code,
                vulnerabilities: vulnerabilities,
                performance: perf_issues,
                complexity: calculate_complexity(files),
                suggestions: generate_improvements()
            }
        }
    }
}
```

## Why Local Use Cases Matter (Assessed)

1. **Data locality:** proven for applications that keep data in the built-in store. Do not state "all data stays local" as a default.
2. **No network hop for database calls:** the database is built in. Do not attach a latency label without a benchmark.
3. **Offline use:** possible for local workloads in the tested scope. Full offline distribution is not proven.
4. **Hardware adaptation:** planned. GPU and ARM support are not proven.
5. **Single image:** proven. "Single binary" is not the right description.
6. **Scale later:** planned. The same-code deployment model is not proven.

## Getting Started Locally (Removed — Unshipped Commands)

The original draft listed `curl ... get.aerosls.dev` and `simi` commands. Those commands are not shipped and were removed. Use `README.md` and `deploy/deploy.sh` for the real build and QEMU boot steps.

---

## Market Opportunities (Internal Hypotheses — Not Public Claims)

The original "replacement targets" sections made unproven claims that AeroSLS replaces Docker, Kubernetes, Nomad, Consul, Vault, AWS Lambda, Kafka, Datadog, Auth0/Okta, and Temporal. Those claims were removed because the ledger does not prove them.

Use these internal hypotheses only for planning:

| Hypothesis | Status | What must be proven first |
| --- | --- | --- |
| A single bootable system with a built-in database and web console is easier to operate at small edge sites than a full container stack. | Planned | A side-by-side deployment demo with a measured operations comparison. |
| Partitions, quotas, RBAC, and POSIX environments can isolate small internal services without Docker or Kubernetes. | Proven (limited) for the tested scope; business advantage is Planned. | A migration example from one container stack and a supportable operations guide. |
| A built-in relational database, vector store, and message queues can reduce the number of services a small site must operate. | Database and vector store are Proven; message queues are Proven (limited). | A packaged reference app and operations runbook. |
| Cold partition migration and two-node failover can support simple edge failover. | Proven (limited) to tested scenarios; product fit is Planned. | A live customer-style failover drill. |
| ARM64/Raspberry Pi edge devices could run the same image. | Planned | ARM64 build, userspace, and hardware test evidence. Do not claim this today. |
| A built-in LLM gateway or RAG appliance could serve local AI. | Planned | Gateway code, model runtime evidence, and a security review. Do not claim this today. |

### Safe public framing

AeroSLS is a self-contained operating system for x86-64 and QEMU deployments. It includes persistent storage, a relational database with SQL, a vector store, a REST API, a web console, partitions, quotas, RBAC, and POSIX environments. It runs without Docker or Kubernetes.

Do not publish claims that AeroSLS replaces Kubernetes, Consul, Vault, Kafka, Datadog, Auth0, Temporal, or a full cloud platform. Do not publish market sizes, cost savings, uptime percentages, latency numbers, or "no cold start" claims without new evidence in [AeroSLS-Marketing-Claims-Ledger.md](AeroSLS-Marketing-Claims-Ledger.md).
