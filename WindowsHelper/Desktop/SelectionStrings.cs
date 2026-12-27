namespace LocalAIBaseTools;

internal sealed partial class MainWindow
{
    // The cross-platform catalog is embedded read-only. Keep Windows-specific
    // guidance here so a Windows release does not change the Mac app bundle.
    static string ToolbarHint() => Design.Language switch
    {
        "zh-Hans" => "选中文字后，工具栏会自动出现。只有点击工具后，才会将选区发送给 AI。",
        "zh-Hant" => "選取文字後，工具列會自動出現。只有點選工具後，才會將選取內容傳送給 AI。",
        "de" => "Markiere Text, um die Symbolleiste einzublenden. Erst ein Klick auf ein Werkzeug sendet die Auswahl an die KI.",
        "es" => "Selecciona texto para mostrar la barra. Solo se envía a la IA al pulsar una herramienta.",
        "fr" => "Sélectionnez du texte pour afficher la barre. Seul un clic sur un outil envoie la sélection à l’IA.",
        "it" => "Seleziona il testo per mostrare la barra. Il testo viene inviato all’IA solo quando scegli uno strumento.",
        "ja" => "テキストを選択するとツールバーが表示されます。ツールをクリックしたときだけ選択範囲が AI に送信されます。",
        "ko" => "텍스트를 선택하면 도구 모음이 표시됩니다. 도구를 클릭해야 선택한 내용이 AI로 전송됩니다.",
        "pt" => "Selecione o texto para ver a barra. A seleção só é enviada à IA ao clicar numa ferramenta.",
        "ru" => "Выделите текст, чтобы открыть панель. Текст отправляется ИИ только при нажатии на инструмент.",
        "hi" => "टेक्स्ट चुनने पर टूलबार दिखेगा। टूल पर क्लिक करने पर ही चुना हुआ टेक्स्ट AI को भेजा जाएगा।",
        "ar" => "حدّد نصًا لإظهار شريط الأدوات. لا يُرسل النص إلى الذكاء الاصطناعي إلا عند النقر على أداة.",
        _ => "Select text to show the toolbar. Your selection goes to AI only when you click a tool."
    };

    static string LoginLabel() => Design.Language switch
    {
        "zh-Hans" => "使用 ChatGPT 登录", "zh-Hant" => "使用 ChatGPT 登入",
        "de" => "Mit ChatGPT anmelden", "es" => "Iniciar sesión con ChatGPT",
        "fr" => "Se connecter avec ChatGPT", "it" => "Accedi con ChatGPT",
        "ja" => "ChatGPT でログイン", "ko" => "ChatGPT로 로그인",
        "pt" => "Entrar com o ChatGPT", "ru" => "Войти через ChatGPT",
        "hi" => "ChatGPT से साइन इन करें", "ar" => "تسجيل الدخول باستخدام ChatGPT",
        _ => "Sign in with ChatGPT"
    };
}
