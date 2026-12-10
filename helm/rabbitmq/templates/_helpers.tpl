{{- define "rabbitmq.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: vprofile
app.kubernetes.io/component: queue
{{ include "rabbitmq.selectorLabels" . }}
{{- end }}

{{- define "rabbitmq.selectorLabels" -}}
app: {{ .Values.name }}
tier: queue
{{- end }}

{{- define "rabbitmq.secretName" -}}
{{- default .Values.auth.secretName .Values.auth.existingSecret -}}
{{- end }}
