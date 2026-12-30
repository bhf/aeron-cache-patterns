{{- define "recorder.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "recorder.postgresSelectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}-postgres
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* part-of=aeroncache is what the shared `make logs` selects on. */}}
{{- define "recorder.commonLabels" -}}
app.kubernetes.io/part-of: aeroncache
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "recorder.databaseSecret" -}}
{{- if .Values.postgres.enabled -}}
{{ .Release.Name }}-database
{{- else -}}
{{ required "database.existingSecret is required when postgres.enabled is false" .Values.database.existingSecret }}
{{- end -}}
{{- end }}
