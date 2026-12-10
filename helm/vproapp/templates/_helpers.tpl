{{- define "vproapp.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: vprofile
app.kubernetes.io/component: web
{{ include "vproapp.selectorLabels" . }}
{{- end }}

{{- define "vproapp.selectorLabels" -}}
app: {{ .Values.name }}
{{- end }}
