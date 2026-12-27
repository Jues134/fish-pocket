// The words the bridge puts on its cards and rows, in the languages of the app. The bridge
// writes most of them in Chinese only; build.mjs puts `say` in their place, and stops when a
// newer bridge says something that is not here.
import { workerData } from 'node:worker_threads'

type Language = 'zh' | 'zh-Hant' | 'en' | 'ja' | 'ko' | 'es'

export function languageOf(tag: unknown): Language {
  const parts = typeof tag === 'string' ? tag.toLowerCase().split(/[-_]/) : []
  if (parts[0] === 'zh') return parts.some(part => part === 'hant' || part === 'tw' || part === 'hk' || part === 'mo') ? 'zh-Hant' : 'zh'
  return parts[0] === 'ja' || parts[0] === 'ko' || parts[0] === 'es' ? parts[0] : 'en'
}

const language = languageOf((workerData as { locale?: unknown } | null)?.locale)

/** Which of the languages a request brings its words in to take, best first. */
export const languages = (): readonly string[] =>
  language === 'zh' ? ['zh-CN', 'zh', 'en'] : language === 'zh-Hant' ? ['zh-Hant', 'zh-TW', 'zh-CN', 'zh', 'en'] : [language, 'en', 'zh-CN', 'zh']

/** By the Chinese the bridge has; `%1`, `%2` are what it fills in. `zh` where ours differs. */
export const WORDS: Record<string, Partial<Record<Language, string>>> = {
  '允许执行工具「%1」？': { 'zh-Hant': '允許執行工具「%1」？', en: 'Allow the tool “%1”?', ja: 'ツール「%1」の実行を許可しますか？', ko: '도구 “%1” 실행을 허용할까요?', es: '¿Permitir la herramienta «%1»?' },
  需要审批: { 'zh-Hant': '需要核准', en: 'Needs approval', ja: '承認が必要', ko: '승인 필요', es: 'Requiere aprobación' },
  允许一次: { 'zh-Hant': '允許一次', en: 'Allow Once', ja: '1 回許可', ko: '한 번 허용', es: 'Permitir una vez' },
  拒绝: { 'zh-Hant': '拒絕', en: 'Reject', ja: '拒否', ko: '거부', es: 'Rechazar' },
  '批准这个计划并退出计划模式？': { 'zh-Hant': '核准這份計畫並結束計畫模式？', en: 'Approve this plan and leave plan mode?', ja: 'この計画を承認して計画モードを終了しますか？', ko: '이 계획을 승인하고 계획 모드를 종료할까요?', es: '¿Aprobar este plan y salir del modo plan?' },
  批准计划: { 'zh-Hant': '核准計畫', en: 'Approve plan', ja: '計画を承認', ko: '계획 승인', es: 'Aprobar el plan' },
  继续规划: { 'zh-Hant': '繼續規劃', en: 'Keep planning', ja: '計画を続ける', ko: '계획 계속하기', es: 'Seguir planificando' },
  取消: { 'zh-Hant': '取消', en: 'Cancel', ja: 'キャンセル', ko: '취소', es: 'Cancelar' },
  计划审阅: { 'zh-Hant': '計畫審閱', en: 'Plan review', ja: '計画の確認', ko: '계획 검토', es: 'Revisión del plan' },
  需要确认: { 'zh-Hant': '需要確認', en: 'Needs confirmation', ja: '確認が必要', ko: '확인 필요', es: 'Requiere confirmación' },
  需要用户输入: { zh: '需要你输入', 'zh-Hant': '需要你輸入', en: 'Needs your input', ja: '入力が必要です', ko: '입력이 필요해요', es: 'Se necesita tu respuesta' },
  请输入回答: { 'zh-Hant': '請輸入回答', en: 'Type an answer', ja: '回答を入力', ko: '답변을 입력하세요', es: 'Escribe una respuesta' },
  '请回答以下 %1 个问题': { 'zh-Hant': '請回答以下 %1 個問題', en: 'Answer these %1 questions', ja: '次の %1 件の質問に答えてください', ko: '다음 질문 %1개에 답해 주세요', es: 'Responde a estas %1 preguntas' },
  需要回答: { 'zh-Hant': '需要回答', en: 'Needs an answer', ja: '回答が必要', ko: '답변 필요', es: 'Requiere respuesta' },
  提交回答: { 'zh-Hant': '送出回答', en: 'Submit answer', ja: '回答を送信', ko: '답변 보내기', es: 'Enviar respuesta' },
  提交: { 'zh-Hant': '送出', en: 'Submit', ja: '送信', ko: '보내기', es: 'Enviar' },
  '用户取消了问答。': { 'zh-Hant': '使用者取消了問答。', en: 'The user dismissed the questions.', ja: 'ユーザーが質問をキャンセルしました。', ko: '사용자가 질문을 취소했어요.', es: 'El usuario canceló las preguntas.' },
  工具: { 'zh-Hant': '工具', en: 'tool', ja: 'ツール', ko: '도구', es: 'herramienta' },
  工具调用: { 'zh-Hant': '工具呼叫', en: 'Tool call', ja: 'ツール呼び出し', ko: '도구 호출', es: 'Llamada a herramienta' },
  新对话: { 'zh-Hant': '新對話', en: 'New Session', ja: '新しい会話', ko: '새 대화', es: 'Nueva sesión' },
  任务清单: { 'zh-Hant': '任務清單', en: 'To-Do List', ja: 'ToDo リスト', ko: '할 일 목록', es: 'Lista de tareas' },
  '%1/%2 已完成': { 'zh-Hant': '%1/%2 已完成', en: '%1/%2 done', ja: '%1/%2 完了', ko: '%1/%2 완료', es: '%1/%2 completadas' },
  执行计划: { 'zh-Hant': '執行計畫', en: 'Plan', ja: '実行計画', ko: '실행 계획', es: 'Plan' },
  正在压缩上下文: { 'zh-Hant': '正在壓縮上下文', en: 'Compacting context', ja: 'コンテキストを圧縮中', ko: '컨텍스트 압축 중', es: 'Compactando el contexto' },
  已压缩上下文: { 'zh-Hant': '已壓縮上下文', en: 'Context compacted', ja: 'コンテキストを圧縮しました', ko: '컨텍스트를 압축했어요', es: 'Contexto compactado' },
  '已压缩 %1 条历史记录（约 %2 tokens）': { 'zh-Hant': '已壓縮 %1 則歷史記錄（約 %2 tokens）', en: 'Compacted %1 history items (~%2 tokens)', ja: '%1 件の履歴を圧縮しました（約 %2 トークン）', ko: '기록 %1개를 압축했어요(약 %2 토큰)', es: 'Se compactaron %1 elementos del historial (~%2 tokens)' },
  '已压缩 %1 条历史记录': { 'zh-Hant': '已壓縮 %1 則歷史記錄', en: 'Compacted %1 history items', ja: '%1 件の履歴を圧縮しました', ko: '기록 %1개를 압축했어요', es: 'Se compactaron %1 elementos del historial' },
  压缩上下文失败: { 'zh-Hant': '壓縮上下文失敗', en: 'Context compaction failed', ja: 'コンテキストの圧縮に失敗しました', ko: '컨텍스트 압축에 실패했어요', es: 'No se pudo compactar el contexto' },
  压缩上下文已中断: { 'zh-Hant': '壓縮上下文已中斷', en: 'Context compaction was interrupted', ja: 'コンテキストの圧縮が中断されました', ko: '컨텍스트 압축이 중단됐어요', es: 'Se interrumpió la compactación del contexto' },
  '当前模型「%1」不支持图片输入，请先切换到支持图片输入的模型。': { zh: '当前模型「%1」看不了图片，请先换一个能看图片的模型。', 'zh-Hant': '目前的模型「%1」看不了圖片，請先換一個能看圖片的模型。', en: 'The current model “%1” can’t read images. Switch to one that can.', ja: '現在のモデル「%1」は画像を読み取れません。画像に対応したモデルに切り替えてください。', ko: '현재 모델 “%1”은(는) 이미지를 볼 수 없어요. 이미지를 볼 수 있는 모델로 바꿔 주세요.', es: 'El modelo actual, «%1», no puede ver imágenes. Cambia a uno que sí pueda.' },
  'Agent 模式只能在发送第一条消息前选择。': { 'zh-Hant': 'Agent 模式只能在傳送第一則訊息前選擇。', en: 'The agent preset can only be chosen before the first message.', ja: 'エージェントのプリセットは最初のメッセージを送る前にだけ選べます。', ko: '에이전트 프리셋은 첫 메시지를 보내기 전에만 선택할 수 있어요.', es: 'El modo del agente solo se puede elegir antes del primer mensaje.' },
  '请在 DeepSeek Harness 设置 → 模型中配置或登录模型提供商凭据。': { zh: '请在手机上的 Fish Pocket 里设置好模型。', 'zh-Hant': '請在手機上的 Fish Pocket 裡設定好模型。', en: 'Set up a model in Fish Pocket on the phone.', ja: 'iPhone の Fish Pocket でモデルを設定してください。', ko: '휴대폰의 Fish Pocket에서 모델을 설정하세요.', es: 'Configura un modelo en Fish Pocket en el teléfono.' },
  '在 DeepSeek Harness 中配置模型凭据': { zh: '在手机上设置模型', 'zh-Hant': '在手機上設定模型', en: 'Set up a model on the phone', ja: 'iPhone でモデルを設定', ko: '휴대폰에서 모델 설정', es: 'Configurar un modelo en el teléfono' },
  '打开 DeepSeek Harness → 设置 → 模型 配置提供商凭据': { zh: '打开 Fish Pocket → 探索 → 模型设置', 'zh-Hant': '打開 Fish Pocket → 探索 → 模型設定', en: 'Open Fish Pocket → Explore → Model Settings', ja: 'Fish Pocket →「見つける」→「モデル設定」を開く', ko: 'Fish Pocket → 탐색 → 모델 설정 열기', es: 'Abre Fish Pocket → Explorar → Ajustes del modelo' },
  '[图片]': { 'zh-Hant': '[圖片]', en: '[Image]', ja: '[画像]', ko: '[이미지]', es: '[Imagen]' },
  '[文件 %1]': { 'zh-Hant': '[檔案 %1]', en: '[File %1]', ja: '[ファイル %1]', ko: '[파일 %1]', es: '[Archivo %1]' },
  '…（共 %1 项，只列出一部分）': { 'zh-Hant': '…（共 %1 項，只列出一部分）', en: '… (%1 in all, some shown)', ja: '…（全 %1 件のうち一部を表示）', ko: '…(전체 %1개 중 일부만 표시)', es: '… (%1 en total; se muestran algunos)' },
  '[附件 %1]': { 'zh-Hant': '[附件 %1]', en: '[Attachment %1]', ja: '[添付 %1]', ko: '[첨부 %1]', es: '[Adjunto %1]' },
  // The app's own mode (preset-chat in ios.patch.yml), in the app's words: AgentPresetViews.ownCopy.
  '聊天模式': { 'zh-Hant': '聊天模式', en: 'Chat mode', ja: 'チャットモード', ko: '채팅 모드', es: 'Modo chat' },
  '聊天、联网搜索和画图，也能看你发的图片和文本文件。默认关闭思考，回复更快。读不了 PDF 和 Word，也用不了本机能力、浏览器和 Mini Apps，需要时换成标准模式。': { 'zh-Hant': '聊天、上網搜尋和畫圖，也能看你傳的圖片和文字檔。預設關閉思考，回覆更快。無法讀取 PDF 和 Word，也無法使用本機能力、瀏覽器和 Mini Apps，需要時請改用標準模式。', en: "Chats, searches the web and draws, and reads the pictures and text files you send. Reasoning is off by default, so replies come faster. It can't read PDF or Word files or use device capabilities, the browser or Miniapps; switch to Standard mode for those.", ja: 'チャット、Web 検索、画像生成ができ、送った画像やテキストファイルも読めます。思考はデフォルトでオフなので、返信が速くなります。PDF や Word は読めず、デバイス機能、ブラウザ、ミニアプリも使えません。必要なときは標準モードに切り替えてください。', ko: '대화, 웹 검색, 그림 그리기를 하고 보낸 이미지와 텍스트 파일도 읽어요. 기본적으로 사고가 꺼져 있어 답장이 더 빨라요. PDF와 Word 파일은 읽을 수 없고 기기 기능, 브라우저, 미니 앱도 쓸 수 없어요. 필요하면 표준 모드로 바꾸세요.', es: 'Conversa, busca en la web y dibuja, y lee las imágenes y los archivos de texto que envías. El razonamiento está desactivado de forma predeterminada, así que responde más rápido. No puede leer archivos PDF ni Word, ni usar las funciones del dispositivo, el navegador o las Miniapps; para eso, cambia al modo estándar.' },
  '…（已截断 %1 个字符）': { 'zh-Hant': '…（已截斷 %1 個字元）', en: '… (%1 characters cut)', ja: '…（%1 文字を省略）', ko: '…(%1자 생략)', es: '… (%1 caracteres omitidos)' },
}

export function say(words: string, ...values: unknown[]): string {
  return (WORDS[words]?.[language] ?? words).replace(/%(\d)/g, (_, n: string) => String(values[Number(n) - 1] ?? ''))
}

// ── The labels of the choices ──────────────────────────────────────────────
// The bridge has these in eight languages, without Traditional Chinese and Korean.

type Labels = { permissions: Record<string, { label: string, description: string }>, presets: Record<string, { name: string, description: string }>, selections: Record<string, string> }

export const LABELS: Partial<Record<Language, Labels>> = {
  'zh-Hant': {
    permissions: {
      'read-only': { label: '僅可查看', description: '只能讀取工作區檔案，不修改檔案，也不執行會修改內容的操作。' },
      'workspace-write': { label: '工作區內修改', description: '可以在工作區和允許的暫存目錄裡寫入；超出範圍的重試需要核准。' },
      'danger-full-access': { label: '完全權限', description: '可以存取所有檔案和指令，不會跳出核准提示。' },
      auto: { label: '自動審查', description: '不使用沙盒執行；每次原生工具呼叫和 PTC 內層呼叫之前，由同一個模型進行實驗性的審查。' },
    },
    presets: {
      standard: { name: '標準模式', description: '處理程式碼、檔案和資料，適合大多數任務。Agent 會視需要使用搜尋、編輯和終端機等工具。' },
      chat: { name: '聊天模式', description: '接近 DeepSeek 網頁版的對話體驗：視需要上網搜尋、讀取連結後回答。不讀寫檔案，也不執行指令。' },
      ptc: { name: 'PTC 模式', description: '包含標準模式的所有能力，更適合大量呼叫工具，再對結果進行篩選、整理、去除重複、統計或彙整的任務。' },
      minimal: { name: '極簡模式', description: 'Agent 使用終端機和圖片讀取工具，並支援上下文壓縮，適合測試和比較它的基本表現。' },
      cordis: { name: '創造模式', description: '用對話客製 DSH：讓 Agent 撰寫外掛程式，加入新功能或介面；也能組合工具和提示詞，建立自己的模式。' },
    },
    selections: {
      model: '模型', effort: '推理強度', effortDefault: '預設', permission: '權限', preset: 'Agent 模式', presetLockedReason: '只能在傳送第一則訊息前選擇。',
      plan: '計畫模式', team: 'AI 代理團隊協作', teamDescription: '開啟後 Agent 可以組成子代理團隊，用共享的任務看板分工協作；對話開始後再關閉可能影響快取重複使用，增加之後的 token 用量。',
      on: '開啟', off: '關閉', subagentFallback: '子代理', backgroundTaskFallback: '背景任務', stopping: '正在停止',
    },
  },
  ko: {
    permissions: {
      'read-only': { label: '읽기 전용', description: '파일을 읽기만 하고, 수정하거나 변경을 일으키는 작업은 실행하지 않아요.' },
      'workspace-write': { label: '워크스페이스 쓰기', description: '워크스페이스와 허용된 임시 디렉터리 안에서 쓸 수 있어요. 범위를 벗어난 재시도는 승인이 필요해요.' },
      'danger-full-access': { label: '전체 접근 권한', description: '승인 요청 없이 모든 파일과 명령에 접근해요.' },
      auto: { label: '자동 검토', description: '네이티브 도구 호출과 PTC 내부 호출마다 같은 모델이 실험적으로 검토한 뒤, 샌드박스 없이 실행해요.' },
    },
    presets: {
      standard: { name: '표준 모드', description: '코드, 파일, 자료를 다루며 대부분의 작업에 알맞아요. 에이전트가 필요에 따라 검색, 편집, 터미널 같은 도구를 써요.' },
      chat: { name: '채팅 모드', description: 'DeepSeek 웹과 비슷한 대화 경험이에요. 필요하면 웹을 검색하고 링크를 읽어 답해요. 파일을 읽거나 쓰지 않고 명령도 실행하지 않아요.' },
      ptc: { name: 'PTC 모드', description: '표준 모드의 모든 기능을 포함해요. 도구를 한꺼번에 호출하고 결과를 추리고, 정리하고, 중복을 없애고, 집계하거나 요약하는 작업에 더 알맞아요.' },
      minimal: { name: '미니멀 모드', description: '에이전트가 터미널과 이미지 읽기를 쓰고 컨텍스트 압축을 지원해요. 기본 성능을 시험하고 비교하기에 좋아요.' },
      cordis: { name: '크리에이터 모드', description: '대화로 DSH를 바꿔요. 에이전트가 플러그인을 작성해 새 기능이나 화면을 더하고, 도구와 프롬프트를 조합해 나만의 모드를 만들 수 있어요.' },
    },
    selections: {
      model: '모델', effort: '추론 강도', effortDefault: '기본값', permission: '권한', preset: '에이전트 모드', presetLockedReason: '첫 메시지를 보내기 전에만 선택할 수 있어요.',
      plan: '계획 모드', team: '에이전트 팀 협업', teamDescription: '켜면 에이전트가 하위 에이전트 팀을 꾸려 공유 작업 보드로 나눠서 일해요. 대화 도중에 끄면 캐시 재사용이 줄어 토큰 사용량이 늘 수 있어요.',
      on: '켬', off: '끔', subagentFallback: '하위 에이전트', backgroundTaskFallback: '백그라운드 작업', stopping: '중지 중',
    },
  },
}

/** The table to read in place of the bridge's own, in the languages it does not have. */
export const labels = (kind: keyof Labels): never | undefined => LABELS[language]?.[kind] as never | undefined
