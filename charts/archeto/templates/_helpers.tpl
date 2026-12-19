{{/* The object name prefix: the release name, with the chart name added unless it already holds it. */}}
{{- define "archeto.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (default .Chart.Name .Values.nameOverride) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/* Pod labels and the Deployment/Service selector. */}}
{{- define "archeto.selectorLabels" -}}
app.kubernetes.io/name: {{ default .Chart.Name .Values.nameOverride }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "archeto.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "archeto.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: archeto
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- end -}}

{{- define "archeto.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "archeto.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/* The server image: a digest wins over a tag; the tag defaults to the chart's appVersion. */}}
{{- define "archeto.image" -}}
{{- if .Values.image.digest -}}
{{ .Values.image.repository }}@{{ .Values.image.digest }}
{{- else -}}
{{ .Values.image.repository }}:{{ default .Chart.AppVersion .Values.image.tag }}
{{- end -}}
{{- end -}}

{{- define "archeto.tailscaleImage" -}}
{{- $i := .Values.tailscale.image -}}
{{ $i.repository }}:{{ $i.tag }}{{ if $i.digest }}@{{ $i.digest }}{{ end }}
{{- end -}}

{{- define "archeto.sqlite" -}}{{- if eq .Values.database.type "sqlite" -}}true{{- end -}}{{- end -}}

{{/* "true" when /data is a PersistentVolumeClaim rather than an emptyDir. */}}
{{- define "archeto.dataPersistent" -}}
{{- if or (eq .Values.database.type "sqlite") .Values.storage.data.persistence.enabled -}}true{{- end -}}
{{- end -}}

{{- define "archeto.dataClaimName" -}}
{{- default (printf "%s-data" (include "archeto.fullname" .)) .Values.storage.data.persistence.existingClaim -}}
{{- end -}}

{{- define "archeto.tailscaleStateSecret" -}}
{{- default (printf "%s-tailscale-state" (include "archeto.fullname" .)) .Values.tailscale.state.secretName -}}
{{- end -}}

{{- define "archeto.strategy" -}}
{{- $t := .Values.strategy.type -}}
{{- if eq $t "auto" -}}{{- $t = ternary "Recreate" "RollingUpdate" (eq .Values.database.type "sqlite") -}}{{- end -}}
{{- if and (eq .Values.database.type "sqlite") (ne $t "Recreate") -}}
{{- fail "strategy.type must be Recreate (or auto) for database.type=sqlite: a rolling update would run a second writer on one database file" -}}
{{- end -}}
{{- $t -}}
{{- end -}}

{{/*
One secret-bearing environment variable, by reference only.
  ref            -> NAME_REF=<pointer>   (the server resolves it; a pointer wins over a value)
  existingSecret -> NAME from secretKeyRef
Setting both is refused; setting neither is an error when `required`, else renders nothing.
Usage: include "archeto.secretEnv" (dict "name" "SECRET_KEY_BASE" "spec" .Values.secrets.secretKeyBase "path" "secrets.secretKeyBase" "required" true)
*/}}
{{- define "archeto.secretEnv" -}}
{{- $s := .spec -}}
{{- if and $s.ref $s.existingSecret -}}
{{- fail (printf "%s: set only one of existingSecret and ref" .path) -}}
{{- else if $s.ref -}}
- name: {{ .name }}_REF
  value: {{ $s.ref | quote }}
{{- else if $s.existingSecret -}}
- name: {{ .name }}
  valueFrom:
    secretKeyRef:
      name: {{ $s.existingSecret | quote }}
      key: {{ $s.key | quote }}
{{- else if .required -}}
{{- fail (printf "%s: set %s.existingSecret (a Secret you made) or %s.ref (a *_REF pointer)" .path .path .path) -}}
{{- end -}}
{{- end -}}

{{/* A cluster-wide guard that the server class outranks what it must not lose to. */}}
{{- define "archeto.priorityFloor" -}}
{{- $p := .Values.priorityClass -}}
{{- max (int $p.ci) (int $p.nodeController) (int $p.nodeWorker) -}}
{{- end -}}

{{/* `tailscale serve` config: the tailnet name over HTTPS to the server's own port. */}}
{{- define "archeto.tailscaleServe" -}}
{{- $target := printf "http://127.0.0.1:%d" (int .Values.server.port) -}}
{{- dict "TCP" (dict "443" (dict "HTTPS" true)) "Web" (dict "${TS_CERT_DOMAIN}:443" (dict "Handlers" (dict "/" (dict "Proxy" $target)))) | toPrettyJson -}}
{{- end -}}
