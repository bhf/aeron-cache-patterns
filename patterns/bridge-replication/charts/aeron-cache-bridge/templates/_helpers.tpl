{{/*
Expand the name of the chart.
*/}}
{{- define "aeron-cache-bridge.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name. If the release name contains the chart name it is used as
the full name, so installing as "aeron-cache-bridge" yields plain resource names.
*/}}
{{- define "aeron-cache-bridge.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
ConfigMap name. Defaults to "<fullname>-config" so it tracks the release.
*/}}
{{- define "aeron-cache-bridge.configmapName" -}}
{{- printf "%s-config" (include "aeron-cache-bridge.fullname" .) -}}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "aeron-cache-bridge.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels. part-of=aeroncache keeps it in reach of the shared `make logs` selector.
*/}}
{{- define "aeron-cache-bridge.labels" -}}
helm.sh/chart: {{ include "aeron-cache-bridge.chart" . }}
{{ include "aeron-cache-bridge.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: aeroncache
{{- end }}

{{/*
Selector labels
*/}}
{{- define "aeron-cache-bridge.selectorLabels" -}}
app.kubernetes.io/name: {{ include "aeron-cache-bridge.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "aeron-cache-bridge.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "aeron-cache-bridge.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}
