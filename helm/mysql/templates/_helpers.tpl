{{/* Common labels added to every object's metadata. */}}
{{- define "mysql.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: vprofile
app.kubernetes.io/component: database
{{ include "mysql.selectorLabels" . }}
{{- end }}

{{/* Selector labels: kept as "app: vprodb" like the original manifests. Immutable on a StatefulSet. */}}
{{- define "mysql.selectorLabels" -}}
app: {{ .Values.name }}
tier: database
{{- end }}

{{/* Name of the Secret holding MYSQL_ROOT_PASSWORD. */}}
{{- define "mysql.secretName" -}}
{{- default .Values.auth.secretName .Values.auth.existingSecret -}}
{{- end }}
