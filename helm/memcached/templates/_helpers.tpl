{{- define "memcached.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: vprofile
app.kubernetes.io/component: cache
{{ include "memcached.selectorLabels" . }}
{{- end }}

{{- define "memcached.selectorLabels" -}}
app: {{ .Values.name }}
{{- end }}
