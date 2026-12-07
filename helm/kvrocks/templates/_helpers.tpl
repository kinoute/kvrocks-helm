{{- define "kvrocks.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* 47 characters at most: the longest suffix, "-haproxy-metrics", must fit in 63. */}}
{{- define "kvrocks.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 47 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 47 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 47 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "kvrocks.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ include "kvrocks.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
The annotations of a resource: its own, which win, then commonAnnotations. Pod templates and
volume claim templates never take commonAnnotations: a change there would restart every pod,
and a StatefulSet cannot change its claims at all.
Usage: include "kvrocks.annotations" (dict "root" . "own" .Values.service.annotations)
*/}}
{{- define "kvrocks.annotations" -}}
{{- $annotations := merge (dict) (default (dict) .own) (default (dict) .root.Values.commonAnnotations) }}
{{- with $annotations }}
annotations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/* Selector labels of one component. Usage: include "kvrocks.selectorLabels" (dict "root" . "component" "kvrocks") */}}
{{- define "kvrocks.selectorLabels" -}}
app.kubernetes.io/name: {{ include "kvrocks.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/* Image reference. Usage: include "kvrocks.image" (dict "root" . "image" .Values.image "defaultTag" .Chart.AppVersion) */}}
{{- define "kvrocks.image" -}}
{{- $registry := default .image.registry .root.Values.global.imageRegistry }}
{{- if .image.digest }}
{{- printf "%s/%s@%s" $registry .image.repository .image.digest }}
{{- else }}
{{- printf "%s/%s:%s" $registry .image.repository (default .defaultTag .image.tag) }}
{{- end }}
{{- end }}

{{- define "kvrocks.imagePullSecrets" -}}
{{- with .Values.global.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{- define "kvrocks.isReplication" -}}
{{- if eq .Values.architecture "replication" }}true{{- end }}
{{- end }}

{{- define "kvrocks.replicaCount" -}}
{{- if include "kvrocks.isReplication" . }}{{ .Values.replicaCount }}{{ else }}1{{ end }}
{{- end }}

{{/*
Sentinels that must agree, both that the master is down (Sentinel's quorum) and on the pod
HAProxy sends writes to. A strict majority: only one pod at a time can have one. A smaller
quorum lets a single Sentinel start the failover of a healthy master; a larger one never
fails over once the master's own Sentinel is gone with it.
*/}}
{{- define "kvrocks.majority" -}}
{{- add (div (int .Values.replicaCount) 2) 1 }}
{{- end }}

{{/*
The scripts ConfigMap carries a hash of its content in its name. A mounted ConfigMap is
updated in place, so during an upgrade a pod that has not restarted yet would otherwise
run the new scripts with its old environment.
*/}}
{{- define "kvrocks.scriptsConfigMapName" -}}
{{- $hash := include "kvrocks.scriptsData" . | sha256sum | trunc 7 }}
{{- printf "%s-scripts-%s" (include "kvrocks.fullname" .) $hash }}
{{- end }}

{{- define "kvrocks.scriptsData" -}}
{{- range $path, $_ := .Files.Glob "files/scripts/*.sh" }}
{{ base $path }}: |
  {{- $.Files.Get $path | nindent 2 }}
{{- end }}
{{- end }}

{{/* The port in clear for the traffic inside the release: the client port without TLS. */}}
{{- define "kvrocks.internalPort" -}}
{{- if .Values.tls.enabled }}{{ .Values.tls.internalPort }}{{ else }}{{ .Values.port }}{{ end }}
{{- end }}

{{- define "kvrocks.headlessServiceName" -}}
{{- printf "%s-headless" (include "kvrocks.fullname" .) }}
{{- end }}

{{/* DNS suffix shared by every Kvrocks pod: <pod>.<this domain> */}}
{{- define "kvrocks.peersDomain" -}}
{{- printf "%s.%s.svc.%s" (include "kvrocks.headlessServiceName" .) .Release.Namespace .Values.clusterDomain }}
{{- end }}

{{/* Fully qualified name of one pod. Usage: include "kvrocks.podFqdn" (dict "root" . "ordinal" 0) */}}
{{- define "kvrocks.podFqdn" -}}
{{- printf "%s-%d.%s" (include "kvrocks.fullname" .root) (int .ordinal) (include "kvrocks.peersDomain" .root) }}
{{- end }}

{{- define "kvrocks.secretName" -}}
{{- default (include "kvrocks.fullname" .) .Values.auth.existingSecret }}
{{- end }}

{{- define "kvrocks.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "kvrocks.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/* The password as an environment variable, shared by every container that needs it. */}}
{{- define "kvrocks.passwordEnv" -}}
- name: KVROCKS_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "kvrocks.secretName" . }}
      key: {{ .Values.auth.secretKey }}
{{- end }}

{{/*
A value as kvrocks.conf expects it. Helm reads YAML numbers as floats and would print a
large integer as 2.68e+08; an unquoted YAML yes/no arrives as a boolean.
*/}}
{{- define "kvrocks.configValue" -}}
{{- if kindIs "bool" . }}
{{- ternary "yes" "no" . }}
{{- else if and (kindIs "float64" .) (eq (floor .) .) }}
{{- int64 . }}
{{- else }}
{{- . }}
{{- end }}
{{- end }}

{{/*
A Kubernetes memory quantity in MiB, such as 3Gi, 3072Mi, 4G or a plain number of bytes.
Prints nothing for a form it does not read, an exponent or milli-bytes for instance: the caller
then skips its check rather than refuse a quantity Kubernetes accepts.
Usage: include "kvrocks.memoryMiB" .Values.resources.limits.memory
*/}}
{{- define "kvrocks.memoryMiB" -}}
{{- $bytesPerMiB := 1048576.0 }}
{{- $bytesPerUnit := dict "" 1.0 "k" 1000.0 "M" 1000000.0 "G" 1000000000.0 "T" 1000000000000.0 "Ki" 1024.0 "Mi" 1048576.0 "Gi" 1073741824.0 "Ti" 1099511627776.0 }}
{{- if or (kindIs "float64" .) (kindIs "int64" .) (kindIs "int" .) }}
{{- divf (float64 .) $bytesPerMiB }}
{{- else if regexMatch "^[0-9]+(\\.[0-9]+)?[A-Za-z]*$" (toString .) }}
{{- $number := regexReplaceAll "[A-Za-z]+$" (toString .) "" }}
{{- $unit := trimPrefix $number (toString .) }}
{{- if hasKey $bytesPerUnit $unit }}
{{- divf (mulf (float64 $number) (get $bytesPerUnit $unit)) $bytesPerMiB }}
{{- end }}
{{- end }}
{{- end }}

{{/*
An HAProxy time written <n>ms or <n>s, the forms the schema allows, in milliseconds.
Usage: include "kvrocks.milliseconds" "500ms"
*/}}
{{- define "kvrocks.milliseconds" -}}
{{- if hasSuffix "ms" . }}
{{- trimSuffix "ms" . | int64 }}
{{- else }}
{{- mul (trimSuffix "s" . | int64) 1000 }}
{{- end }}
{{- end }}

{{/*
Settings the chart writes itself; letting `config` override them would break the topology.
And rename-command, which would hide from the chart's scripts the commands they rely on: with
CLIENT renamed, the fencing could no longer pause the writes of an isolated master. And the
two settings of a replica the failover relies on, which `config` would set on every pod at
once: replicas that take writes drift from their master, and with a priority of 0 Sentinel
can promote none of them, so none is ever ready.
*/}}
{{- define "kvrocks.reservedConfigKeys" -}}
bind port dir pidfile log-dir daemonize cluster-enabled requirepass masterauth slaveof replicaof replica-announce-ip replica-announce-port tls-port tls-cert-file tls-key-file tls-ca-cert-file tls-auth-clients tls-protocols tls-replication rename-command slave-read-only slave-priority
{{- end }}

{{/* Fails the render on values that would produce a broken or unsafe deployment. */}}
{{- define "kvrocks.validate" -}}
{{- if and (not .Values.auth.existingSecret) (not .Values.auth.password) }}
{{- fail "Kvrocks always requires a password: set auth.existingSecret or auth.password" }}
{{- end }}
{{- if regexMatch "[\\s\"'\\\\]" (toString .Values.auth.password) }}
{{- fail "auth.password must not contain whitespace, quotes or backslashes: HAProxy sends it in its health checks" }}
{{- end }}
{{- if .Values.tls.enabled }}
{{- if not .Values.tls.existingSecret }}
{{- fail "tls.enabled needs tls.existingSecret, the Secret with the server certificate" }}
{{- end }}
{{- if and .Values.tls.authClients (not .Values.tls.ca.secret) }}
{{- fail "tls.authClients needs tls.ca.secret, the CA client certificates must chain to" }}
{{- end }}
{{- if and .Values.tls.clientSecret (not .Values.tls.ca.secret) }}
{{- fail "tls.clientSecret needs tls.ca.secret: helm test checks the server certificate against that CA" }}
{{- end }}
{{- if eq (int .Values.tls.internalPort) (int .Values.port) }}
{{- fail "tls.internalPort must differ from port: Kvrocks serves TLS on port and keeps internalPort in clear" }}
{{- end }}
{{- end }}
{{- /* The containers of a pod share its network: two of them cannot listen on one port. */}}
{{- $kvrocksPorts := list (int .Values.port) }}
{{- if .Values.tls.enabled }}
{{- $kvrocksPorts = append $kvrocksPorts (int .Values.tls.internalPort) }}
{{- end }}
{{- if include "kvrocks.isReplication" . }}
{{- $kvrocksPorts = append $kvrocksPorts (int .Values.sentinel.port) }}
{{- end }}
{{- if .Values.metrics.enabled }}
{{- $kvrocksPorts = append $kvrocksPorts (int .Values.metrics.port) }}
{{- end }}
{{- $portsSeen := dict }}
{{- range $port := $kvrocksPorts }}
{{- if hasKey $portsSeen (toString $port) }}
{{- fail (printf "port %d is used twice in the Kvrocks pods: port, tls.internalPort, sentinel.port and metrics.port must differ" $port) }}
{{- end }}
{{- $_ := set $portsSeen (toString $port) true }}
{{- end }}
{{- if and (include "kvrocks.isReplication" .) (eq (int .Values.port) (int .Values.haproxy.healthPort)) }}
{{- fail "haproxy.healthPort must differ from port: HAProxy listens on both" }}
{{- end }}
{{- if and .Values.affinity .Values.nodeAffinity }}
{{- fail "nodeAffinity cannot be set with affinity, which replaces the whole affinity: put the node affinity in affinity" }}
{{- end }}
{{- /* Any other type would let every address through, whatever the ranges say. */}}
{{- if and .Values.service.loadBalancerSourceRanges (ne .Values.service.type "LoadBalancer") }}
{{- fail "service.loadBalancerSourceRanges needs service.type LoadBalancer: no other type filters the clients" }}
{{- end }}
{{- if and .Values.readService.loadBalancerSourceRanges (ne .Values.readService.type "LoadBalancer") }}
{{- fail "readService.loadBalancerSourceRanges needs readService.type LoadBalancer: no other type filters the clients" }}
{{- end }}
{{- /*
What extends the Kvrocks pods must not replace what the chart sets: a duplicate environment
variable or volume would silently take its place, and a mount over one of the chart's paths would
hide its data, its scripts or the write pauses its containers share. The scripts also read three
settings from the environment: a write-holds directory of its own would let the fence lift a pause
the handover holds, and a fence state directory of its own would leave what the fence knew of a
former Kvrocks process for the next one to be fenced on.
*/}}
{{- $chartEnv := list "WRITE_HOLDS_DIR" "FENCE_STATE_DIR" "INFO_SEEN_TIMEOUT_SECONDS" }}
{{- range (include "kvrocks.topologyEnv" . | fromYamlArray) }}
{{- $chartEnv = append $chartEnv .name }}
{{- end }}
{{- range .Values.extraEnv }}
{{- if has .name $chartEnv }}
{{- fail (printf "extraEnv: %s is set by the chart" .name) }}
{{- end }}
{{- end }}
{{- range .Values.extraVolumes }}
{{- if has .name (list "data" "config" "scripts" "tmp" "metrics-auth" "tls-server" "tls-ca") }}
{{- fail (printf "extraVolumes: the chart already has a volume named %s" .name) }}
{{- end }}
{{- end }}
{{- range .Values.extraVolumeMounts }}
{{- $path := clean .mountPath }}
{{- range $chartPath := list "/var/lib/kvrocks" "/etc/kvrocks" "/scripts" "/tmp" "/tls" }}
{{- if or (eq $path $chartPath) (hasPrefix (printf "%s/" $chartPath) $path) }}
{{- fail (printf "extraVolumeMounts: %s is under %s, which the chart mounts" $path $chartPath) }}
{{- end }}
{{- end }}
{{- end }}
{{- range .Values.sidecars }}
{{- if has .name (list "kvrocks" "metrics" "metrics-auth" "sentinel" "fence") }}
{{- fail (printf "sidecars: the chart already has a container named %s" .name) }}
{{- end }}
{{- end }}
{{- /*
The extra labels go next to the selector labels: set again, one of those would be written twice,
which the install refuses with an unclear error, and any other value would take the pods out of
their StatefulSet, Deployment and Services.
*/}}
{{- $selectorKeys := include "kvrocks.selectorLabels" (dict "root" . "component" "kvrocks") | fromYaml | keys | sortAlpha }}
{{- range $value, $labels := dict "commonLabels" .Values.commonLabels "podLabels" .Values.podLabels "haproxy.podLabels" .Values.haproxy.podLabels }}
{{- range $key := $selectorKeys }}
{{- if hasKey ($labels | default dict) $key }}
{{- fail (printf "%s: %s is a label the chart selects its pods by" $value $key) }}
{{- end }}
{{- end }}
{{- end }}
{{- /*
Kvrocks reads a key in any case, and a value with a line break adds a line of its own: either
would slip a reserved setting past the check below. The namespace tokens are credentials, and
`config` is stored in a ConfigMap, in clear.
*/}}
{{- range $key, $value := .Values.config }}
{{- if hasPrefix "namespace." (lower $key) }}
{{- fail (printf "config.%s: namespace tokens are credentials, and config is stored in a ConfigMap" $key) }}
{{- end }}
{{- if not (regexMatch "^[a-z0-9._-]+$" $key) }}
{{- fail (printf "config.%s: a key is lowercase letters, digits, dots, dashes and underscores, as kvrocks.conf spells it" $key) }}
{{- end }}
{{- if regexMatch "[\\r\\n]" (toString $value) }}
{{- fail (printf "config.%s must fit on one line: a line break would start a setting of its own" $key) }}
{{- end }}
{{- end }}
{{- range $key := splitList " " (include "kvrocks.reservedConfigKeys" .) }}
{{- if hasKey $.Values.config $key }}
{{- fail (printf "config.%s is managed by the chart and cannot be overridden" $key) }}
{{- end }}
{{- end }}
{{- /*
Kvrocks fills its block cache up to rocksdb.block_cache_size, 4 GB unless set, on top of its
write buffers. Past the memory limit it is killed, and a master killed hands nothing over: the
cache gets at most half the limit, the other half is for the write buffers and the connections.
*/}}
{{- $limits := get (.Values.resources | default dict) "limits" | default dict }}
{{- $memoryLimit := get $limits "memory" }}
{{- $limitMiB := include "kvrocks.memoryMiB" $memoryLimit }}
{{- if and $memoryLimit $limitMiB }}
{{- $kvrocksDefaultBlockCacheMiB := 4096 }}
{{- $blockCacheIsSet := hasKey .Values.config "rocksdb.block_cache_size" }}
{{- $blockCacheMiB := float64 (toString (index .Values.config "rocksdb.block_cache_size" | default $kvrocksDefaultBlockCacheMiB)) }}
{{- $maxBlockCacheMiB := floor (divf (float64 $limitMiB) 2) }}
{{- if gt $blockCacheMiB $maxBlockCacheMiB }}
{{- $origin := ternary "" ", Kvrocks' default" $blockCacheIsSet }}
{{- /* A limit in bytes reads as a number, which would print as 4.294967296e+09. */}}
{{- $limitText := ternary (printf "%d" (int64 $memoryLimit)) (toString $memoryLimit) (kindIs "string" $memoryLimit | not) }}
{{- fail (printf "config.rocksdb.block_cache_size (%d MB%s) must be at most half of resources.limits.memory (%s): set it to %d or less. Kvrocks fills that cache on top of its write buffers, and a master killed for lack of memory hands nothing over" (int64 $blockCacheMiB) $origin $limitText (int64 $maxBlockCacheMiB)) }}
{{- end }}
{{- end }}
{{- if include "kvrocks.isReplication" . }}
{{- /*
The failure scenarios only run with 3 pods: with more, the handover keeps its write pause
across more Sentinels than it was measured with.
*/}}
{{- if ne (int .Values.replicaCount) 3 }}
{{- fail "replication runs exactly 3 pods (replicaCount: 3): the failure scenarios cover no other count" }}
{{- end }}
{{- /* An emptyDir does not survive a restart of every pod, as in a password rotation. */}}
{{- if not .Values.persistence.enabled }}
{{- fail "replication needs persistence.enabled: without volumes, a restart of every pod at once starts over with an empty database" }}
{{- end }}
{{- /* Removed from config, the setting falls back to Kvrocks' default, which is no. */}}
{{- if ne (include "kvrocks.configValue" (get (.Values.config | default dict) "use-rsid-psync")) "yes" }}
{{- fail "config.use-rsid-psync must stay yes in replication mode: without it, a former master that comes back with unreplicated writes can resume replication from its sequence number alone and silently diverge from the new master" }}
{{- end }}
{{- /* A drain that stops more pods than this leaves no Sentinel majority, so no failover. */}}
{{- $maxUnavailable := sub (int .Values.replicaCount) (int (include "kvrocks.majority" .)) }}
{{- if and .Values.podDisruptionBudget.enabled (gt (int .Values.podDisruptionBudget.maxUnavailable) $maxUnavailable) }}
{{- fail (printf "podDisruptionBudget.maxUnavailable must be at most %d with %d pods: a drain must leave a majority of Sentinels" $maxUnavailable (int .Values.replicaCount)) }}
{{- end }}
{{- if not .Values.image.digest }}
{{- $version := trimPrefix "v" (default .Chart.AppVersion .Values.image.tag) }}
{{- if and (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+" $version) (not (semverCompare ">=2.16.0-0" $version)) }}
{{- fail (printf "image.tag %s: replication needs Kvrocks 2.16.0 or later, the first with CLIENT PAUSE WRITE" $version) }}
{{- end }}
{{- end }}
{{- if ge (int .Values.switchover.pauseMilliseconds) (int .Values.sentinel.downAfterMilliseconds) }}
{{- fail "switchover.pauseMilliseconds must be lower than sentinel.downAfterMilliseconds, or Sentinel declares the paused master down" }}
{{- end }}
{{- /*
After a handover the former master holds writes for the pause, and HAProxy closes the connections
still open to it after `fall` failed role checks: past the pause, their writes reach a replica.
The schema already enforces the format and bounds both, so that the product cannot overflow; a
render that skips it must not compare garbage.
*/}}
{{- $checkInterval := toString .Values.haproxy.check.interval }}
{{- if not (regexMatch "^[1-9][0-9]{0,5}(ms|s)$" $checkInterval) }}
{{- fail (printf "haproxy.check.interval %s: write a whole number of milliseconds or seconds above 0, up to six digits, as in 500ms or 1s" $checkInterval) }}
{{- end }}
{{- $cutMilliseconds := mul (int64 .Values.haproxy.check.fall) (include "kvrocks.milliseconds" $checkInterval | int64) }}
{{- if ge $cutMilliseconds (int64 .Values.switchover.pauseMilliseconds) }}
{{- fail (printf "haproxy.check.fall times haproxy.check.interval (%d ms) must be lower than switchover.pauseMilliseconds (%d): after a handover the former master holds writes that long, and HAProxy must cut the connections still open to it first" $cutMilliseconds (int64 .Values.switchover.pauseMilliseconds)) }}
{{- end }}
{{- /*
The preStop hook of a master runs the handover: up to 15 s for every Sentinel to see the
replicas as replicas (INFO_SEEN_TIMEOUT_SECONDS of kvrocks-switchover.sh), the write pause,
then at worst the whole failover timeout of Sentinel. Kvrocks then stops and flushes its WAL.
Killed before, the pod leaves the failover to finish without it, writes paused.
*/}}
{{- $infoSeenSeconds := 15 }}
{{- $stopSeconds := 30 }}
{{- $handoverSeconds := div (add (int64 .Values.switchover.pauseMilliseconds) (int64 .Values.sentinel.failoverTimeoutMilliseconds) 999) 1000 }}
{{- $minGraceSeconds := add $infoSeenSeconds $handoverSeconds $stopSeconds }}
{{- if lt (int64 .Values.terminationGracePeriodSeconds) $minGraceSeconds }}
{{- fail (printf "terminationGracePeriodSeconds must be at least %d: the handover of a master can wait %d s for the Sentinels, then take switchover.pauseMilliseconds plus sentinel.failoverTimeoutMilliseconds, and Kvrocks needs %d s to stop" $minGraceSeconds $infoSeenSeconds $stopSeconds) }}
{{- end }}
{{- end }}
{{- end }}

{{- /* Settings both the kvrocks and the sentinel scripts read. */}}
{{- define "kvrocks.topologyEnv" -}}
- name: POD_NAME
  valueFrom:
    fieldRef:
      fieldPath: metadata.name
- name: KVROCKS_ARCHITECTURE
  value: {{ .Values.architecture | quote }}
- name: KVROCKS_STATEFULSET
  value: {{ include "kvrocks.fullname" . | quote }}
- name: KVROCKS_PEERS_DOMAIN
  value: {{ include "kvrocks.peersDomain" . | quote }}
- name: KVROCKS_REPLICAS
  value: {{ include "kvrocks.replicaCount" . | quote }}
- name: KVROCKS_PORT
  value: {{ include "kvrocks.internalPort" . | quote }}
- name: SENTINEL_PORT
  value: {{ .Values.sentinel.port | quote }}
- name: SENTINEL_MASTER_NAME
  value: {{ .Values.sentinel.masterName | quote }}
- name: SENTINEL_MAJORITY
  value: {{ include "kvrocks.majority" . | quote }}
- name: SWITCHOVER_PAUSE_MS
  value: {{ .Values.switchover.pauseMilliseconds | int64 | quote }}
- name: SENTINEL_FAILOVER_TIMEOUT_MS
  value: {{ .Values.sentinel.failoverTimeoutMilliseconds | int64 | quote }}
{{ include "kvrocks.passwordEnv" . }}
{{- end }}
