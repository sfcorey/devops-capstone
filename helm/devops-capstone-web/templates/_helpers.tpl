{{- define "devops-capstone-web.name" -}}
{{- required "nameOverride is required" .Values.nameOverride -}}
{{- end -}}

{{- define "devops-capstone-web.selectorLabels" -}}
app.kubernetes.io/name: {{ include "devops-capstone-web.name" . | quote }}
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end -}}

{{- define "devops-capstone-web.labels" -}}
{{ include "devops-capstone-web.selectorLabels" . }}
app.kubernetes.io/part-of: {{ required "project is required" .Values.project | quote }}
app.kubernetes.io/component: {{ include "devops-capstone-web.name" . | quote }}
devops-capstone.io/environment: {{ required "environment is required" .Values.environment | quote }}
{{- end -}}
