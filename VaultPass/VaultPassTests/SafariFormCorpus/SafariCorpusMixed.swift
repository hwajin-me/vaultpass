/// Written after the word tables, without adjusting them first: these show how well
/// recognition carries over to forms it was not made for.
extension SafariCorpusForm {
    static let mixed: [SafariCorpusForm] = [
        .init("login", "header sign-in beside a sign-up", #"""
            <div><form class=top action="/login"><input x="username" name=login placeholder=Login><input x="current-password" type=password name=pass placeholder=Pass><button>Go</button></form></div>
            <h1>Join us today</h1><form action="/signup"><input x="email" name=reg_email__ placeholder="Your e-mail"><input x="new-password" type=password name=reg_passwd__ placeholder="Choose a password"><button>Join</button></form>
            """#),
        .init("login", "customer number and PIN password", "de", #"""
            <h2>Anmeldung zum Kundenportal</h2><form><label>Benutzerkennung oder E-Mail<input x="username" name=uid></label><label>Kennwort<input x="current-password" type=password name=kw></label><button>Einloggen</button></form>
            """#),
        .init("login", "Italian", "it", #"""
            <form><label>Nome utente<input x="username" name=uid></label><label>Password<input x="current-password" type=password name=pwd></label><button>Accedi</button></form>
            """#),
        .init("login", "phone and password", "zh-TW", #"""
            <h1>會員登入</h1><form><input x="username" name=acc placeholder="手機號碼"><input x="current-password" type=password name=pwd placeholder="密碼"><button>登入</button></form>
            """#),
        .init("login", "domain-style labels, test ids", #"""
            <div><h1>Log in to your workspace</h1><input x="username" data-testid="login-email-input" type=text><input x="current-password" data-testid="login-password-input" type=password><button data-testid=submit>Continue</button></div>
            """#),
        .init("sign-up", "business account", #"""
            <form action="/trial"><label>Work email*<input x="email" name=work_email></label><label>First name*<input x="given-name" name=fname></label><label>Last name*<input x="family-name" name=lname></label><label>Company name*<input x="organization" name=company_name></label><label>Company size<select x="-" name=size><option>1-10</option><option>11-50</option><option>51-200</option></select></label><label>Phone number<input x="tel" name=phone_number></label><label>Set a password*<input x="new-password" type=password name=password></label><button>Start free trial</button></form>
            """#),
        .init("sign-up", "French", "fr", #"""
            <h1>Créer un compte</h1><form><label>Adresse e-mail<input x="email" name=mail></label><label>Choisissez un mot de passe<input x="new-password" type=password name=mdp></label><label>Confirmez le mot de passe<input x="confirm-password" type=password name=mdp2></label><label>Date de naissance (facultatif)<input x="bday" name=ddn placeholder="jj/mm/aaaa"></label><button>S’inscrire</button></form>
            """#),
        .init("sign-up", "Chinese", "zh-CN", #"""
            <form id=reg><input x="username" name=uname placeholder="设置用户名"><input x="new-password" type=password name=p1 placeholder="设置密码"><input x="confirm-password" type=password name=p2 placeholder="确认密码"><input x="tel" name=mobile placeholder="请输入手机号"><input x="one-time-code" name=vcode placeholder="短信验证码" maxlength=6><button>立即注册</button></form>
            """#),
        .init("one-time code", "authenticator app", #"""
            <form><label for=c>Authentication code</label><input x="one-time-code" id=c name=app_otp placeholder=XXXXXX><button>Verify</button></form>
            """#),
        .init("one-time code", "bare code after sign-in", #"""
            <h2>Check your phone</h2><p>Enter the 6-digit code we texted you.</p><form><input x="one-time-code" name=code inputmode=numeric autocomplete=one-time-code></form>
            """#),
        .init("one-time code", "French", "fr", #"""
            <p>Un SMS vous a été envoyé.</p><form><label>Code reçu par SMS<input x="one-time-code" name=codeSms maxlength=6></label><button>Valider</button></form>
            """#),
        .init("address", "Brazilian", "pt-BR", #"""
            <form><label>CEP<input x="postal-code" name=cep></label><label>Endereço<input x="address-line1" name=endereco></label><label>Número<input x="-" name=num></label><label>Complemento<input x="address-line2" name=compl></label><label>Bairro<input x="-" name=bairro></label><label>Cidade<input x="address-level2" name=cidade></label><label>Estado<select x="address-level1" name=uf><option>RJ</option><option>SP</option></select></label></form>
            """#),
        .init("address", "Australian checkout", "en-AU", #"""
            <form><input x="email" id=checkout_email placeholder="Email or mobile phone number" type=email><input x="given-name" id=TextField0 placeholder="First name (optional)"><input x="family-name" id=TextField1 placeholder="Last name"><input x="street-address" id=TextField2 placeholder=Address><input x="address-level2" id=TextField3 placeholder=Suburb><select x="address-level1" name=zone><option value=NSW>New South Wales</option><option value=VIC>Victoria</option></select><input x="postal-code" id=TextField4 placeholder=Postcode><input x="tel" id=TextField5 placeholder="Phone (optional)"></form>
            """#),
        .init("address", "Spanish delivery", "es", #"""
            <form><label>Nombre y apellidos<input x="name" name=nombre></label><label>Dirección<input x="address-line1" name=dir></label><label>Piso, puerta<input x="address-line2" name=piso></label><label>Código postal<input x="postal-code" name=cp></label><label>Población<input x="address-level2" name=pob></label><label>Provincia<input x="address-level1" name=prov></label><label>País<input x="country" name=pais></label><label>Móvil<input x="tel" name=mov></label></form>
            """#),
        .init("address", "Korean shop order", "ko", #"""
            <form><dl><dt>주문하시는 분</dt><dd><input x="name" name=ordName></dd><dt>휴대전화</dt><dd><input x="tel" name=m1 maxlength=3>-<input x="tel" name=m2 maxlength=4>-<input x="tel" name=m3 maxlength=4></dd><dt>이메일 주소</dt><dd><input x="email" name=ordEmail></dd><dt>배송지 주소</dt><dd><input x="postal-code" name=post><input x="address-line1" name=addr1><input x="address-line2" name=addr2></dd><dt>배송시 요청사항</dt><dd><input x="-" name=req></dd></dl></form>
            """#),
        .init("person", "insurance quote", "en-GB", #"""
            <form><fieldset><legend>About you</legend><label>Title<select x="honorific-prefix" name=t><option>Mr</option><option>Mrs</option><option>Miss</option></select></label><label>First name<input x="given-name" name=f></label><label>Last name<input x="family-name" name=l></label></fieldset><fieldset><legend>What is your date of birth?</legend><label>Day<input x="bday-day" name=d maxlength=2></label><label>Month<input x="bday-month" name=m maxlength=2></label><label>Year<input x="bday-year" name=y maxlength=4></label></fieldset><label>Vehicle registration<input x="-" name=reg></label><label>What is your occupation?<input x="organization-title" name=occ></label></form>
            """#),
        .init("person", "clinic registration", "ja", #"""
            <form><label>氏名（漢字）<input x="name" name=n1></label><label>氏名（カナ）<input x="kana-name" name=n2></label><label>性別<select x="sex" name=s><option>男性</option><option>女性</option></select></label><label>生年月日<input x="bday" name=b placeholder="例）1990/01/01"></label><label>携帯電話番号<input x="tel" name=t></label><label>勤務先<input x="organization" name=w></label><label>緊急連絡先 氏名<input x="name!" name=e></label></form>
            """#),
        .init("person", "school form with a guardian", #"""
            <form><label>Student’s full name<input x="name" name=student></label><label>Birth date<input x="bday" name=birth type=date></label><label>Guardian name<input x="name!" name=guardian></label><label>Guardian phone<input x="tel!" name=gphone></label></form>
            """#),
        .init("document", "tax form", "en-US", #"""
            <form><label>Your SSN<input x="ssn" type=password name=taxpayerSSN></label><label>Spouse’s SSN<input x="ssn!" type=password name=spouseSSN></label><label>Filing status<select x="-" name=fs><option>Single</option><option>Married</option></select></label><label>Occupation<input x="organization-title" name=occ></label></form>
            """#),
        .init("document", "visa application", #"""
            <h2>Passport information</h2><form><label>Passport/Travel document number<input x="passport-number" name=tdn></label><label>Place of issue<input x="document-country" name=poi></label><div><span>Passport expiration date</span><select x="document-expiry-month" name=em><option value="">MM</option><option>01</option><option>02</option><option>03</option><option>04</option><option>05</option><option>06</option><option>07</option><option>08</option><option>09</option><option>10</option><option>11</option><option>12</option></select><select x="document-expiry-year" name=ey><option value="">YYYY</option><option>2027</option><option>2028</option><option>2029</option><option>2030</option></select></div><label>Country of birth<input x="-" name=cob></label></form>
            """#),
        .init("document", "age check without an ID", "ko", #"""
            <form><label>이름<input x="name" name=nm></label><label>주민번호 앞 6자리 + 뒤 1자리<input x="kr-rrn" name=j maxlength=7></label><label>통신사<select x="-" name=tc><option>SKT</option><option>KT</option><option>LGU+</option></select></label><label>휴대폰 번호<input x="tel" name=p></label></form>
            """#),
        .init("card", "Italian", "it", #"""
            <form><label>Numero carta<input x="cc-number" name=nc></label><label>Scadenza (MM/AA)<input x="cc-exp" name=sc></label><label>CVV2<input x="cc-csc" name=cv></label><label>Intestatario carta<input x="cc-name" name=ic></label></form>
            """#),
        .init("card", "hosted frame", #"""
            <form><input x="cc-number" id=credit-card-number name=credit-card-number type=tel placeholder="•••• •••• •••• ••••"><input x="cc-exp" id=expiration type=tel placeholder="MM/YY"><input x="cc-csc" id=cvv type=tel placeholder="•••"></form>
            """#),
        .init("card", "split expiry boxes", #"""
            <form><label>Cardholder’s name<input x="cc-name" name=chn></label><label>Card number<input x="cc-number" name=pan></label><label>Expiry month<input x="cc-exp-month" name=em maxlength=2></label><label>Expiry year<input x="cc-exp-year" name=ey maxlength=2></label><label>Issue number<input x="-" name=issue></label><label>Security code (3 digits)<input x="cc-csc" name=sc></label></form>
            """#),
        .init("card", "Chinese", "zh-CN", #"""
            <form><label>银行卡号<input x="cc-number" name=no></label><label>有效期<input x="cc-exp" name=ex placeholder="月/年"></label><label>安全码<input x="cc-csc" name=sc></label><label>持卡人姓名<input x="cc-name" name=h></label></form>
            """#),
        .init("bank and business", "UK payee", "en-GB", #"""
            <form><label>Payee name<input x="-" name=payee></label><label>Sort code<input x="bank-routing" name=sort></label><label>Account number<input x="bank-account" name=accNo maxlength=8></label><label>Reference<input x="-" name=ref></label></form>
            """#),
        .init("bank and business", "Spanish invoice", "es", #"""
            <form><label>Razón social<input x="organization" name=rs></label><label>NIF/CIF<input x="tax-number" name=nif></label><label>Número de cuenta (IBAN)<input x="bank-iban" name=iban></label><label>Titular de la cuenta<input x="bank-holder" name=tit></label></form>
            """#),
        .init("travel", "guests of one booking", #"""
            <form><fieldset><legend>Guest 1</legend><label>First name<input x="given-name" name=guest_1_first></label><label>Last name<input x="family-name" name=guest_1_last></label></fieldset><fieldset><legend>Guest 2</legend><label>First name<input x="given-name!" name=guest_2_first></label><label>Last name<input x="family-name!" name=guest_2_last></label></fieldset><label>Estimated arrival time<input x="-" name=eta></label></form>
            """#),
        .init("travel", "search and newsletter only", #"""
            <form role=search><input x="-" name=s placeholder="Where to?"></form><form><input x="email" name=EMAIL type=email placeholder="Get deals by email"><button>Subscribe</button></form>
            """#),
    ]
}

extension SafariCorpusForm {
    /// Recognition round: ARIA references, section tokens, split card dates, honeypots and
    /// multilingual address, sign-in and code forms.
    static let recognition: [SafariCorpusForm] = [
        .init("login", "ARIA labels by reference", #"""
            <form><span id=ul>Email or username</span><input x="username" aria-labelledby=ul name=f1>
            <span id=pl>Password</span><input x="current-password" type=password aria-labelledby=pl name=f2><button>Log in</button></form>
            """#),
        .init("login", "email first, German", "de", #"""
            <h1>Anmelden</h1><form><label for=e>E-Mail-Adresse</label><input x="username" id=e name=identifier type=email><button>Weiter</button></form>
            """#),
        .init("login", "phone sign-in, Korean", "ko", #"""
            <h2>로그인</h2><form><label>휴대폰 번호<input x="username" name=mobile type=tel placeholder="01012345678"></label><label>비밀번호<input x="current-password" type=password name=pw></label><button>로그인</button></form>
            """#),
        .init("login", "honeypots and a footer newsletter", #"""
            <h1>Sign in</h1><form action="/login"><label for=em>Email</label><input x="username" id=em name=email type=email>
            <div style="position:absolute;left:-10000px;top:0" aria-hidden=true><label>Leave this empty<input x="-" name=website tabindex=-1 autocomplete=off></label></div>
            <input x="-" name=email_confirm type=email style="display:none">
            <label for=pw>Password</label><input x="current-password" id=pw name=password type=password><button>Sign in</button></form>
            <footer><form action="/subscribe"><input x="email" type=email name=newsletter placeholder="Your email"><button>Subscribe</button></form></footer>
            """#),
        .init("login", "Spanish, username", "es", #"""
            <form><label>Usuario<input x="username" name=usuario></label><label>Contraseña<input x="current-password" type=password name=clave></label><button>Entrar</button></form>
            """#),
        .init("sign-up", "hint by aria-describedby", #"""
            <form><label for=n>Full name</label><input x="name" id=n name=fullname><label for=m>Email</label><input x="email" id=m name=mail type=email>
            <label for=a>Create password</label><input x="new-password" id=a type=password name=pass aria-describedby=ah><p id=ah>At least 8 characters</p>
            <label for=b>Confirm password</label><input x="confirm-password" id=b type=password name=pass2><button>Sign up</button></form>
            """#),
        .init("sign-up", "change password, German", "de", #"""
            <h2>Passwort ändern</h2><form><label>Aktuelles Passwort<input x="current-password" type=password name=alt></label><label>Neues Passwort<input x="new-password" type=password name=neu></label><label>Neues Passwort wiederholen<input x="confirm-password" type=password name=neu2></label><button>Speichern</button></form>
            """#),
        .init("sign-up", "Japanese, kana and phone", "ja", #"""
            <h2>会員登録</h2><form><dl><dt>メールアドレス</dt><dd><input x="email" name=mail type=email></dd><dt>パスワード</dt><dd><input x="new-password" type=password name=pw></dd><dt>パスワード（確認）</dt><dd><input x="confirm-password" type=password name=pw2></dd><dt>電話番号</dt><dd><input x="tel" name=tel type=tel></dd></dl><button>登録する</button></form>
            """#),
        .init("one-time code", "six boxes, Korean, token on the first", "ko", #"""
            <h2>인증번호 6자리를 입력하세요</h2><form><input x="one-time-code" autocomplete=one-time-code maxlength=1 inputmode=numeric name=c1><input x="one-time-code" maxlength=1 inputmode=numeric name=c2><input x="one-time-code" maxlength=1 inputmode=numeric name=c3><input x="one-time-code" maxlength=1 inputmode=numeric name=c4><input x="one-time-code" maxlength=1 inputmode=numeric name=c5><input x="one-time-code" maxlength=1 inputmode=numeric name=c6><button>확인</button></form>
            """#),
        .init("one-time code", "Japanese confirmation code", "ja", #"""
            <h2>2段階認証</h2><form><label>確認コード<input x="one-time-code" name=otp inputmode=numeric maxlength=6></label><button>確認</button></form>
            """#),
        .init("card", "checkout with month and year selects", #"""
            <h2>Payment</h2><form><label>Name on card<input x="cc-name" name=holder></label><label>Card number<input x="cc-number" name=pan inputmode=numeric></label>
            <label>Expiration<select x="cc-exp-month" name=exp_month><option value="">MM</option><option>01</option><option>02</option><option>03</option><option>04</option><option>05</option><option>06</option><option>07</option><option>08</option><option>09</option><option>10</option><option>11</option><option>12</option></select></label>
            <select x="cc-exp-year" name=exp_year aria-label="Expiration year"><option value="">YY</option><option value="26">26</option><option value="27">27</option><option value="28">28</option><option value="29">29</option><option value="30">30</option><option value="31">31</option><option value="32">32</option><option value="33">33</option><option value="34">34</option><option value="35">35</option></select>
            <label>CVC<input x="cc-csc" name=cvc maxlength=4 inputmode=numeric></label><button>Pay</button></form>
            """#),
        .init("card", "German, MM/JJ", "de", #"""
            <form><label>Karteninhaber<input x="cc-name" name=inhaber></label><label>Kartennummer<input x="cc-number" name=nummer></label><label>Gültig bis<input x="cc-exp" name=gueltig placeholder="MM/JJ" maxlength=5></label><label>Prüfnummer<input x="cc-csc" name=pruef maxlength=4></label></form>
            """#),
        .init("card", "Korean selects", "ko", #"""
            <form><label>카드 소유자<input x="cc-name" name=owner></label><label>카드 번호<input x="cc-number" name=cardno></label>
            <label>유효기간 월<select x="cc-exp-month" name=mm><option value="">월</option><option>01</option><option>02</option><option>03</option><option>04</option><option>05</option><option>06</option><option>07</option><option>08</option><option>09</option><option>10</option><option>11</option><option>12</option></select></label><label>년<select x="cc-exp-year" name=yy><option value="">년</option><option value="26">26</option><option value="27">27</option><option value="28">28</option><option value="29">29</option><option value="30">30</option><option value="31">31</option><option value="32">32</option><option value="33">33</option><option value="34">34</option><option value="35">35</option></select></label><label>CVC<input x="cc-csc" name=cvc maxlength=3></label></form>
            """#),
        .init("address", "section tokens, shipping then billing", #"""
            <form><h3>Ship to</h3><input x="name" autocomplete="section-ship shipping name" name=s1><input x="address-line1" autocomplete="section-ship shipping address-line1" name=s2><input x="address-level2" autocomplete="section-ship shipping address-level2" name=s3><input x="postal-code" autocomplete="section-ship shipping postal-code" name=s4>
            <h3>Bill to</h3><input x="name" autocomplete="section-bill billing name" name=b1><input x="address-line1" autocomplete="section-bill billing address-line1" name=b2><input x="address-level2" autocomplete="section-bill billing address-level2" name=b3><input x="postal-code" autocomplete="section-bill billing postal-code" name=b4></form>
            """#),
        .init("address", "Korean road and detail address", "ko", #"""
            <form><label>받는 분<input x="name" name=rcv></label><label>우편번호<input x="postal-code" name=zip></label><label>도로명 주소<input x="address-line1" name=road></label><label>상세주소<input x="address-line2" name=detail></label><label>휴대전화<input x="tel" name=hp></label></form>
            """#),
        .init("address", "German street and town", "de", #"""
            <form><label>Vorname<input x="given-name" name=vn></label><label>Nachname<input x="family-name" name=nn></label><label>Straße und Hausnummer<input x="address-line1" name=strasse></label><label>Adresszusatz<input x="address-line2" name=zusatz></label><label>PLZ<input x="postal-code" name=plz></label><label>Ort<input x="address-level2" name=ort></label><label>Land<select x="country" name=land><option value=DE>Deutschland</option><option value=AT>Österreich</option><option value=CH>Schweiz</option></select></label></form>
            """#),
        .init("address", "French", "fr", #"""
            <form><label>Adresse<input x="address-line1" name=adresse></label><label>Complément d’adresse<input x="address-line2" name=complement></label><label>Code postal<input x="postal-code" name=cp></label><label>Ville<input x="address-level2" name=ville></label><label>Pays<select x="country" name=pays><option value=FR>France</option><option value=BE>Belgique</option></select></label></form>
            """#),
        .init("address", "Spanish", "es", #"""
            <form><label>Nombre<input x="given-name" name=nombre></label><label>Apellidos<input x="family-name" name=apellidos></label><label>Dirección<input x="address-line1" name=direccion></label><label>Piso, puerta<input x="address-line2" name=piso></label><label>Código postal<input x="postal-code" name=cp></label><label>Ciudad<input x="address-level2" name=ciudad></label><label>Provincia<input x="address-level1" name=provincia></label></form>
            """#),
        .init("person", "full identity", "en-US", #"""
            <form><label>Title<select x="honorific-prefix" name=title><option value="">-</option><option>Mr</option><option>Ms</option><option>Dr</option></select></label>
            <label>First name<input x="given-name" name=first></label><label>Middle name<input x="additional-name" name=middle></label><label>Last name<input x="family-name" name=last></label>
            <label>Company<input x="organization" name=company></label><label>Email<input x="email" name=email type=email></label><label>Phone<input x="tel" name=phone type=tel></label>
            <label>Address line 1<input x="address-line1" name=a1></label><label>Address line 2<input x="address-line2" name=a2></label><label>Address line 3<input x="address-line3" name=a3></label>
            <label>City<input x="address-level2" name=city></label><label>State<input x="address-level1" name=state></label><label>ZIP code<input x="postal-code" name=zip></label>
            <label>Country<select x="country" name=country><option value="">Select</option><option>United States</option><option>Canada</option><option>South Korea</option></select></label></form>
            """#),
        .init("address", "one street line", "en-US", #"""
            <form><label>Full name<input x="name" name=fullname></label><label>Street address<input x="street-address" name=street></label><label>City<input x="address-level2" name=city></label></form>
            """#),
        .init("address", "one street box", "en-US", #"""
            <form><label>Full name<input x="name" name=fullname></label><label>Street address<textarea x="street-address" name=street></textarea></label><label>City<input x="address-level2" name=city></label><label>Postcode<input x="postal-code" name=pc></label></form>
            """#),
    ]
}
