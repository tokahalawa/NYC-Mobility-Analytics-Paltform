@echo off
setlocal enabledelayedexpansion
cd /d "%~dp0"
if not exist logs mkdir logs

:: ==========================================
:: 0. Define File or Download Latest (Data Ingestion)
:: ==========================================
set DATA_DIR=data\raw
if not exist "%DATA_DIR%" mkdir "%DATA_DIR%"

set FILE=%~1

:: If a file argument is provided, check if it exists in DATA_DIR and use just the filename
if not "%FILE%"=="" (
    if exist "%DATA_DIR%\%FILE%" (
        set "FILE=%~nx1"
    )
)

if "%FILE%"=="" (
    echo.
    echo [0/4] No file specified. Checking for latest data from NYC TLC website...

    :: 1. Calculate the previous month's date using PowerShell
    for /f "delims=" %%a in ('powershell -NoProfile -Command "(Get-Date).AddMonths(-1).ToString('yyyy-MM')"') do set TARGET_MONTH=%%a

    set FILENAME=fhvhv_tripdata_!TARGET_MONTH!.parquet
    set URL=https://d37ci6vzurychx.cloudfront.net/trip-data/!FILENAME!
    set FILE_PATH=%DATA_DIR%\!FILENAME!

    :: 2. Download if not already present locally
    if not exist "!FILE_PATH!" (
        echo Attempting to download: !FILENAME! to %DATA_DIR%...
        curl.exe -s -o "!FILE_PATH!" !URL!

        set SIZE=0
        if exist "!FILE_PATH!" (
            for %%A in ("!FILE_PATH!") do set SIZE=%%~zA
        )

        :: Fallback 1: try two months prior due to publishing delay
        if !SIZE! EQU 0 (
            if exist "!FILE_PATH!" del "!FILE_PATH!"
            echo WARNING: Download failed or file is empty. Trying two months prior...

            for /f "delims=" %%a in ('powershell -NoProfile -Command "(Get-Date).AddMonths(-2).ToString('yyyy-MM')"') do set TARGET_MONTH=%%a
            set FILENAME=fhvhv_tripdata_!TARGET_MONTH!.parquet
            set URL=https://d37ci6vzurychx.cloudfront.net/trip-data/!FILENAME!
            set FILE_PATH=%DATA_DIR%\!FILENAME!

            echo Attempting fallback download: !FILENAME! to %DATA_DIR%...
            curl.exe -s -o "!FILE_PATH!" !URL!

            set SIZE=0
            if exist "!FILE_PATH!" (
                for %%A in ("!FILE_PATH!") do set SIZE=%%~zA
            )
        )

        :: Fallback 2: try three months prior due to publishing delay
        if !SIZE! EQU 0 (
            if exist "!FILE_PATH!" del "!FILE_PATH!"
            echo WARNING: Download failed or file is empty. Trying three months prior...

            for /f "delims=" %%a in ('powershell -NoProfile -Command "(Get-Date).AddMonths(-3).ToString('yyyy-MM')"') do set TARGET_MONTH=%%a
            set FILENAME=fhvhv_tripdata_!TARGET_MONTH!.parquet
            set URL=https://d37ci6vzurychx.cloudfront.net/trip-data/!FILENAME!
            set FILE_PATH=%DATA_DIR%\!FILENAME!

            echo Attempting second fallback download: !FILENAME! to %DATA_DIR%...
            curl.exe -s -o "!FILE_PATH!" !URL!

            set SIZE=0
            if exist "!FILE_PATH!" (
                for %%A in ("!FILE_PATH!") do set SIZE=%%~zA
            )

            if !SIZE! EQU 0 (
                if exist "!FILE_PATH!" del "!FILE_PATH!"
                echo WARNING: Could not download valid data for the last 3 months.
            )
        )
    ) else (
        echo Latest file !FILENAME! already exists in %DATA_DIR%. Skipping download.
    )

    :: 3. Use downloaded/existing file if valid; otherwise pick the latest local Parquet file
    set SIZE=0
    if exist "!FILE_PATH!" (
        for %%A in ("!FILE_PATH!") do set SIZE=%%~zA
    )

    if !SIZE! GTR 0 (
        set FILE=!FILENAME!
    ) else (
        echo WARNING: Searching for the latest local Parquet file in %DATA_DIR%...
        for /f "delims=" %%f in ('dir /b /o-d "%DATA_DIR%\*.parquet" 2^>nul') do (
            set FILE=%%f
            goto :found_file
        )
        echo ERROR: No valid Parquet files found online or in %DATA_DIR%!
        pause
        exit /b 1
    )
)

:found_file
echo.
echo ===================================================
echo   STARTING PIPELINE FOR: %FILE%
echo ===================================================
echo [%date% %time%] START %FILE% >> logs\pipeline.log

:: ==========================================
:: 1. Step 1: Silver Transformation (DuckDB)
:: ==========================================
echo.
echo [1/4] Transforming Data (Silver) in DuckDB...

data\duckdb.exe -c "SET VARIABLE source_file = '%FILE%';" -c ".read sql/silver/02_build_silver_duckdb.sql" > logs\1_silver.log 2>&1

findstr /I /C:"Error" logs\1_silver.log >nul
if %errorlevel% equ 0 (
    echo [%date% %time%] FAILED at Silver >> logs\pipeline.log
    echo ERROR: Silver Transformation failed! Check logs\1_silver.log
    pause
    exit /b 1
)
echo [%date% %time%] 1_silver OK >> logs\pipeline.log
echo [OK] Silver Transformation completed.

:: ==========================================
:: 2. Step 2: Load to Gold (PostgreSQL) - WITH RETRIES
:: ==========================================
echo.
echo [2/4] Loading to Gold Layer (PostgreSQL)...

set RETRY_COUNT=0

:retry_gold
docker exec -i nyc_postgres psql -U admin -d nyc_dwh -v ON_ERROR_STOP=1 -v source_file=%FILE% < sql\gold\02_load_gold.sql > logs\2_gold.log 2>&1

if %errorlevel% neq 0 (
    set /a RETRY_COUNT+=1
    if !RETRY_COUNT! lss 3 (
        echo [%date% %time%] Gold Load failed. Retrying (!RETRY_COUNT!/3)... >> logs\pipeline.log
        echo [WARNING] Gold Load failed. Retrying (!RETRY_COUNT!/3) in 5 seconds...
        timeout /t 5 /nobreak >nul
        goto retry_gold
    ) else (
        echo [%date% %time%] FAILED at Gold after 3 retries >> logs\pipeline.log
        echo ERROR: Gold Load failed after 3 retries! Check logs\2_gold.log
        pause
        exit /b 1
    )
)

echo [%date% %time%] 2_gold OK >> logs\pipeline.log
echo [OK] Gold Load completed.

:: ==========================================
:: 3. Step 3: Data Validation
:: ==========================================
echo.
echo [3/4] Validating Data...

docker exec -i nyc_postgres psql -U admin -d nyc_dwh -v ON_ERROR_STOP=1 -v source_file=%FILE% < sql\quality\99_validate.sql > logs\3_validate.log 2>&1

if %errorlevel% neq 0 (
    echo [%date% %time%] FAILED at Validation >> logs\pipeline.log
    echo ERROR: Validation failed! Check logs\3_validate.log
    pause
    exit /b 1
)

echo [%date% %time%] 3_validate OK >> logs\pipeline.log
echo [OK] Validation completed.

:: ==========================================
:: 4. Step 4: Performance Optimization
:: ==========================================
echo.
echo [4/4] Running Performance Optimizations...

docker exec -i nyc_postgres psql -U admin -d nyc_dwh -v ON_ERROR_STOP=1 < sql\gold\03_performance.sql > logs\4_performance.log 2>&1

if %errorlevel% neq 0 (
    echo [WARNING] Performance script failed (optional step). Check logs\4_performance.log
) else (
    echo [OK] Performance Optimizations completed.
)

:: ==========================================
:: 5. Pipeline Completed Successfully
:: ==========================================
echo.
echo ===================================================
echo   PIPELINE COMPLETED SUCCESSFULLY!
echo ===================================================
echo [%date% %time%] PIPELINE OK >> logs\pipeline.log
pause